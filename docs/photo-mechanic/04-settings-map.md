# Installed macOS Settings map

Observed November 24, 2026 in **Photo Mechanic 2026.6, build 9175 (2cfdfbb)**. The Photo Mechanic menu opened a single Settings dialog with a category picker. Each of its 12 categories was opened and inspected. Values marked **observed** reflect the audited Mac’s profile and can vary by installation, snapshot, build, and license. The interaction audit read the controls and exited with Cancel. It did not exercise settings that change files, alter preferences immediately, or clear caches. Private paths and profile-specific text have been omitted. [Build 9175 release notes](https://forums.camerabits.com/index.php?topic=17231.0) · [Camera Bits preferences index](https://docs.camerabits.com/support/solutions/folders/48000664304)

## Dialog controls and persistence

| Control | Role and effect |
| --- | --- |
| Category picker and left/right arrows | Jump to a page or step through the categories in order. The macOS wording is **Settings** in this build. Older Mac builds and Windows use **Preferences**. |
| OK and Cancel | OK applies ordinary page settings. Cancel discards pending ordinary edits. Some actions act directly, such as Empty Now and recording a valid keyboard shortcut. |
| Import and Export | Transfer selected preference groups in a `.PMX` file. Camera Bits says an import ends with app quit and takes effect on relaunch. |
| Variables | Available where the page has variable expressions, including Contact Sheet labels. Disabled on pages with no applicable text fields. |
| Lightning-bolt snapshot controls | Page-specific sets, such as color labels, metadata compatibility, and shortcuts. Applying one can replace multiple values together. |

Edit > Settings provides separate shortcuts for workflow inputs such as autocomplete, Code Replacements, GPS Home, Info Text, sequence values, and job/user/client variables. Ingest, Preview Crop Settings, Metadata Info, Metadata Template, output, and uploader dialogs also have their own controls. See [Documented behaviors and shortcuts](05-documented-behaviors-and-shortcuts.md) for those surfaces. [Backing up preferences](https://docs.camerabits.com/support/solutions/articles/48000341456-backing-up-your-preferences) · [Snapshots](https://docs.camerabits.com/support/solutions/articles/48001142336) · [Edit menu](https://docs.camerabits.com/support/solutions/articles/48001282949-edit-menu)

## 1. General

| Group | Live controls and observed state |
| --- | --- |
| On startup | Radio choices are Do nothing, Restore Contact Sheets from last session, Show Ingest Disks dialog, Show Open contact sheet dialog, and Open empty contact sheet. **Observed** Open empty contact sheet. Restoration is useful when several jobs are in progress. |
| On mount of Camera Disk | Do nothing, Show Ingest dialog, Open as contact sheet(s). **Observed** Show Ingest dialog. Auto Ingest also needs to be enabled separately in Ingest. |
| Color Classes | Eight editable names and eight color wells with the system color picker. **Observed** Red, Orange, Yellow, Green, Blue, Pink, Purple, Trash. These names feed assignment/selection/filter controls. Color-class snapshots package label configurations for workflows such as Adobe Lightroom and Capture One. |
| Color interoperability | Synchronize IPTC Urgency with Color Class and Synchronize Color Class with IPTC/XMP Label. **Observed** Urgency off and Label on. The companion editor needs matching label text for label-based interoperability. |
| Disc Burning | Enable Disc Burning feature. **Observed** off. The File menu can expose the command even when the feature is disabled in the profile. |

[General preferences](https://docs.camerabits.com/support/solutions/articles/48001144865-general-preferences) · [Ingest and Auto Ingest](https://docs.camerabits.com/support/solutions/articles/48000207409-ingesting-photos-with-photo-mechanic)

## 2. Contact Sheet

| Group | Live controls and observed state |
| --- | --- |
| Selection method | Shift toggles with Command extending, Command toggles with Shift extending, or Shift toggles with Option extending. **Observed** Command toggles and Shift extends. Keep this separate from changing a permanently stored photo mark. |
| Default sorting | Sort method picker and reverse-order checkbox. **Observed** Filename and reverse off. This sets a starting behavior. The Contact Sheet toolbar also exposes the active view’s sort, including custom expressions. |
| Navigation behavior | Wrap-around when advancing, create a new Untitled sheet upon resuming with no Contact Sheet window, close the contact-sheet window with the last tab, allow drag arrangements only in Arrangement sort, and rescan on resume. **Observed** wrap-around and Arrangement-only off, create/close/rescan on. Resume rescans pick up external file changes and can add latency on large or slower volumes. |
| Thumbnail generation | Default size slider, Combine Images into single thumbnail, Show soft rotation indicator, Generate high quality thumbnails, Sharpen thumbnails. **Observed** size 7 and all four toggles on. Combining changes thumbnail cardinality for pairs. Higher-quality thumbnails and sharpening involve additional work. |
| Labels | Label-count picker, Label 1–3 variable expressions, Variables palette. **Observed** Filename only. The optional label expressions can pull in job, capture, and camera data. |
| Scrolling and appearance | Scroll wheel sensitivity slider, plus color wells for background, selection, text, selected text, labels, sheet, color-class/star background, and transparent TIFF background. **Observed** sensitivity 5 on the control’s scale. |

[Contact Sheet preferences](https://docs.camerabits.com/support/solutions/articles/48001145135-contact-sheet-preferences)

## 3. Files

| Group | Live controls and observed state |
| --- | --- |
| Creation time | Update creation time of photos with capture time during copy or ingest. **Observed** on. This affects the destination file timestamp as well as the workflow's use of capture data. |
| Deletion | Move photos to Trash when deleting, Never warn when deleting photos, Play move to Trash sound. **Observed** Trash and suppress warnings on, sound off. The display name of a color class, even **Trash**, is separate from deletion settings. |
| Naming | File extension case picker and Renaming method picker. **Observed** lower-case extensions and append letters when needed. The conflict rule is shared by Ingest, Live Ingest, Copy, Rename, Save As, and Uploaders. The dialog describes letters/digits for collisions and a mode that always appends digits. |
| Resolution | Pixels per inch or pixels per cm, default image resolution, and Add Photoshop resolution info to Camera JPEGs during IPTC update. **Observed** pixels per inch, 300, and add resolution info on. Resolution metadata and pixel dimensions are separate. |
| Template paths | Choose locations for user Exporter, HTML, and Uploader templates. Exporter also exposes Edit. |
| Manage file associations | Configure which companion files ride along with their associated photos during supported file operations. This is separate from assigning an external app to open a media format. |

[Files preferences](https://docs.camerabits.com/support/solutions/articles/48001145359-files-preferences)

## 4. Launching

| Group | Live controls and observed state |
| --- | --- |
| Default application to edit photos | Assign default application with Choose, or let the Finder open the file using macOS associations. **Observed** a Photoshop installation assigned. |
| Default application to edit movies | Separate application choice and a system/default mode. **Observed** System Default. |
| Per-format and alternate editors | Set opens per-file-type or custom editor configuration. Choices populate **Edit photo(s) with**. The maximum number of photos to edit at once without a warning is an editable limit. **Observed** 500. |
| Pair behavior | Edit the JPEG photo or Edit the RAW photo when a pair is being shown as one item. **Observed** RAW. A modifier can temporarily choose the other member. This preference governs editor launch. |
| Navigator and Favorites | Choose click gesture for opening a Contact Sheet and optionally expand the Navigator to reveal the opened path. **Observed** double-click opens in a new Contact Sheet and show path off. |
| Photoshop Droplets | Choose the directory that supplies the **Send Photos to Droplet** submenu. |

[Launching preferences](https://docs.camerabits.com/support/solutions/articles/48001145596-launching-preferences) · [Modifier key](https://docs.camerabits.com/support/solutions/articles/48001131428-the-modifier-key)

## 5. IPTC/XMP

Separate three questions when looking at a job's metadata. The format row governs which containers Photo Mechanic can add metadata to. The combined-view menu governs which member supplies what the photographer sees. The duplicate-record menu handles JPEGs with more than one record. None of the observed controls established a universal read priority across RAW, JPEG, an embedded record, and a sidecar.

| Group | Live controls and observed state |
| --- | --- |
| JPEG, TIFF, PSD write | Add embedded IPTC, with XMP always written. **Observed** on. Camera Bits specifies that this setting governs adding records. Existing compatible records may still be updated even when only XMP is configured for addition. |
| TIFF-based RAW write | Allow RAW files to be modified, Add embedded metadata, XMP and IPTC or XMP only, Always create and/or update XMP sidecar file. **Observed** modification and embedding on, XMP and IPTC, sidecar on. The vendor-documented default instead uses sidecars and disables RAW modification. If embedding is allowed and enabled, turning off sidecars chooses the embedded-only mode for this format family. Supported file types vary. |
| DNG write | Its own Allow DNG files to be modified, Add embedded metadata, embedded format picker, and Always create and/or update XMP sidecar file. **Observed** modification and embedding on, XMP only, automatic sidecar off. |
| Combined view | When viewing photos in RAW+JPEG mode use the metadata from the chosen member. **Observed** RAW file. This is a display source setting. The separate **Tools > Update IPTC/XMP** dialog asks which member supplies the metadata for that specific write, then uses configured write policies. |
| Duplicate JPEG records | For JPEGs with multiple IPTC and/or XMP records, choose how to read/update records. **Observed** Read/update the last one. This applies when the JPEG contains duplicate records. |
| Text encoding and separators | Default IPTC Encoding, Write IPTC as Unicode, IPTC Line endings, and delimiter for repeating fields such as keywords and caption writers. **Observed** Mac Roman, Unicode off, CR, and comma. |
| Caption and date | Check spelling of Caption field as you type, Always use today’s date in Metadata (IPTC) Template, Show recently used items in field popup menus, and Metadata (IPTC) Info Date and Time uses. **Observed** spelling and recent items on, today’s date off, and IPTC Date and Time selected. |
| Keyword hierarchy | When updating XMP, add Structured Keywords to hierarchical keywords field only. **Observed** off. The vendor describes the unchecked mode as also making flat keywords available. |
| Compatibility configuration | Restore defaults and compatibility snapshots. Those change a group of settings, so compare the format-specific choices after selecting a snapshot. A restart notice is displayed at the bottom of the pane. The AX capture did not establish which exact control it is attached to. |

The operative distinction for RAW workflows is whether a change writes a sidecar, writes the original, or does both. With settings visible in this profile, a TIFF-based RAW write can affect both. Checking the settings alone does not verify what any particular file type, prior metadata record, or external editor will read. [IPTC/XMP preferences](https://docs.camerabits.com/support/solutions/articles/48001146198-iptc-xmp-preferences) · [Metadata compatibility snapshots](https://docs.camerabits.com/support/solutions/articles/48000361262-maximize-iptc-xmp-external-compatibility) · [Supported formats](https://docs.camerabits.com/support/solutions/articles/48000361354-supported-file-formats) · [Tools menu](https://docs.camerabits.com/support/solutions/articles/48001281093-tools-menu)

## 6. Preview

| Group | Live controls and observed state |
| --- | --- |
| Contact Sheet Edit/Preview | Double-click previews and Option-double-click edits, or the reverse. The hover magnifier always previews. **Observed** plain double-click previews. |
| Contact Sheet coupling | Always make current Preview visible in Contact Sheet, Synchronize single selection between Preview and Contact Sheet, Rescan Contact Sheet when Preview closes, and Close Preview window when editing externally. **Observed** synchronize and close-on-external-edit on, auto-scroll of sheet and rescan-on-close off. |
| Preview presentation | Enlarge photos to fit previews and slide shows, Show soft rotation indicator, Sharpen previews, Auto-center thumbnails in thumbnail gallery, and color wells for background, selected background, selected set, selected set text. **Observed** all four toggles on. The current Preview item and the accumulated selected set have separate visual treatment. |
| Advance | Wrap-around to beginning/end and distinct automatically-advance toggles for Tag, Color Class, and Rating. **Observed** wrap-around off, automatic advance on for all three changes. |
| Zoom and wheel | Control what the mouse wheel does when zoomed, sensitivity slider, and Single clicks toggle Zoom when no tool is active. Command-click is always available as a zoom toggle. **Observed** wheel goes to next/previous photo, sensitivity 50, single-click zoom off. |

[Preview preferences](https://docs.camerabits.com/support/solutions/articles/48001146199-preview-preferences) · [Preview window](https://docs.camerabits.com/support/solutions/articles/48001144384-the-preview-window)

## 7. Caching

| Group | Live controls and observed state |
| --- | --- |
| Disk Cache | Location, Choose, Use Default, maximum size, Empty Disk Cache on Quit, age pruning in days, reserve free space on the cache volume, Empty Now. The screen says a location change takes effect on restart. **Observed** standard user cache location, 100,048 MB limit and reserve, quit clearing on, age pruning on at 10 days. |
| Memory Cache | Percentage slider with a computed MB figure for recent thumbnails and previews. **Observed** 40%, with 26,214 MB displayed. The value displayed depends on machine memory. |
| Sort Cache | Empty Now and age pruning. **Observed** pruning entries after 3 days. The pane describes the cache as improving sort and filter speed when previously browsed folders are reopened. |

The controls manage generated viewing and sort data. A warm cache can save work when revisiting photos. Startup can also include scanning cache records for retention, and the cache volume’s free-space reserve can limit the effective size. The audited values describe one Mac's configuration. [Caching preferences](https://docs.camerabits.com/support/solutions/articles/48001146200-caching-preferences)

## 8. Render Cache

| Group | Live controls and observed state |
| --- | --- |
| RAW preview generation | Enable RAW Rendering, path picker for Adobe DNG Converter, renderer radio buttons for Adobe DNG Converter or Apple ImageIO, and When rendering images policy picker. **Observed** RAW rendering off, Adobe DNG Converter selected, and renderer and policy controls disabled. The disabled policy displayed Only render RAW photos on demand. |
| Rendering policy | Camera Bits documents always render, render on demand via the Toggle Render Quality shortcut, and render when the embedded preview is small. This determines when to incur a separate RAW render. |
| Rendered data | Render Cache size, age pruning, Empty Now. Uses the disk cache location and stores RAW previews and previews for other slow-loading formats. **Observed** 500,096 MB, age pruning on at 30 days. |

The nearby Caching page covers thumbnails and ordinary previews. Render Cache specifically governs slow-generation previews and the optional RAW-render step. The settings text describes how Adobe's renderer can reflect supported RAW adjustments from Adobe applications. [Render Cache preferences](https://docs.camerabits.com/support/solutions/articles/48001146201-render-cache-preferences)

## 9. Color Management

| Group | Live controls and observed state |
| --- | --- |
| Default ICC profile if undetermined | Fallback profile picker. **Observed** Adobe RGB (1998). Images with a determined profile follow the applicable color handling. |
| Display | Independent Color manage thumbnails for display and Color manage previews for display toggles. **Observed** both on. |
| Output | Embed ICC profile into Camera JPEGs during copy or ingest. **Observed** on. This can write profile data to the destination JPEG, separate from display color management. |

[Color management preferences](https://docs.camerabits.com/support/solutions/articles/48001146202-color-management-preferences)

## 10. GPS

| Group | Live controls and observed state |
| --- | --- |
| Display | Distance unit and latitude/longitude format pickers. **Observed** Miles and degrees plus decimal minutes. |
| Reverse geocoding | Language picker and Disable Reverse Geocoding subsystem checkbox. The checkbox takes effect on restart. **Observed** English and subsystem enabled. This feature can derive location fields from coordinates through Camera Bits' service when a geocoding operation is invoked. |

[GPS preferences](https://docs.camerabits.com/support/solutions/articles/48001146203-gps-preferences) · [GPS tools](https://docs.camerabits.com/support/solutions/folders/48000698557)

## 11. Accessibility

| Group | Live controls and observed state |
| --- | --- |
| Caption and schema | Font scale for IPTC Caption field, Metadata (IPTC) Info and Metadata (IPTC) Template customization buttons. **Observed** caption 100%. Per-dialog controls affect field labels, visibility or editing, and row counts. |
| Metadata delivery | Enable Save, Upload and Next button in Metadata (IPTC) Info. **Observed** on. This controls whether the combined commit and delivery action appears. |
| Alerts and quit | Show Notification Center notifications instead of modal alerts where possible and Ask when quitting Photo Mechanic. **Observed** notifications on and quit prompt off. |
| Dialog theme | User interface theme for dialogs and message boxes, with a restart notice. **Observed** Light Mode. |

[Accessibility preferences](https://docs.camerabits.com/support/solutions/articles/48001146204-accessibility-preferences)

## 12. Keyboard Shortcuts

| Group | Live controls and observed state |
| --- | --- |
| Sections | Menus, Contact Sheet, Preview, Metadata (IPTC) Info, and Uploaders. The last two are additions listed for build 9175. Menus lists commands globally. Context sections can bind the same operation differently by window. |
| Assign and remove | Pick a command, click the recorder, and send a key combination. Conflicts within the section are detected. A valid recording saves immediately. The recorder also exposes a delete action for removing a binding. |
| Reset | Reset Shortcut to Default, Reset List to Defaults, Reset All Lists to Defaults. These act at command, section, and app shortcut scopes respectively. |
| Snapshots | The vendor lists Lightroom Classic, Numbers set Color Classes, and Numbers set Star Ratings for macOS. These replace sets of bindings together. |

The installed Preview list assigned **Tab** to **Toggle Preview Panes** and **G** to **Mirror Preview to Second pane**. Pressing G while in single-pane mode during the audit produced no visible change. The Settings entry therefore clarifies the build’s intended routing without claiming a two-pane run. Other observed Preview bindings include **T** for tag, **Z** for zoom, **L** for synchronous scrolling, **C** or **X** for crop mode, and **0–5** for unrated through five stars. The profile can change those bindings. [Custom keyboard shortcuts](https://docs.camerabits.com/support/solutions/articles/48001271746-custom-keyboard-shortcuts) · [Two-up comparison](https://docs.camerabits.com/support/solutions/articles/48000340032-viewing-2-up-previews) · [Build 9175 release notes](https://forums.camerabits.com/index.php?topic=17231.0)

## Coverage

All 12 category pages from the installed picker are represented above. The audit captured outer controls and the installed Preview shortcut pane. Option lists and nested customization, file-association, and importer dialogs were supplemented with Camera Bits documentation where available. The active picker had no Catalog page. The vendor's Plus-only controls are described in [Documented behaviors and shortcuts](05-documented-behaviors-and-shortcuts.md).
