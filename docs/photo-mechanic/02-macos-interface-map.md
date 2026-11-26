# Photo Mechanic on macOS

Live interface map

## Audit basis

Photo Mechanic 2026.6, build 9175 (2cfdfbb), checked on November 24, 2026. The About dialog reported that version, and Camera Bits describes this release as the universal macOS All-in-One binary. The active installation showed the standard Contact Sheet workflow without a **Catalog** menu. An **observed** control was visible or opened in the installed app. A **tested** outcome was exercised with generated JPEGs. Descriptions of some commands below are from Camera Bits, especially actions whose final button would write, transfer, remove or publish files. Current availability can change with the focused window, selection, source volume, file type, external app, entitlement or feature setting. [9175 release notes](https://forums.camerabits.com/index.php?topic=17231.0) · [Official menu documentation](https://docs.camerabits.com/support/solutions/folders/48000703508)

The working Contact Sheet showed 92 RAW and 92 JPEG source files. Under the live filters, 11 items were visible when the audit started. The supplied screenshot showed a different visible count. Those are separate views of the same folder, and the live audit did not establish what accounted for the difference. The test tab contained eight generated JPEGs. The original tab and its initial live zero-selection state were restored afterward. The generated test folder may appear in **Open Recent**.

## Contact Sheet

The Contact Sheet is a folder-backed review surface. Persistent file attributes, active selection, sort order, and visibility filters describe different states. A photographer can rate a frame, filter to see it, and still need to select it before a batch operation. The status bar reports selection count and size, visible logical item count, RAW and other-file totals, unknown files, a path for a single selection, and temporary work such as a completed sort.

| Surface | Control or gesture | Observed behavior or documented result |
| --- | --- | --- |
| Tab strip | Folder tab, close symbol, plus, overflow chevrons | Tabs retain loaded Contact Sheets and carry selection-count badges. Plus opens another tab, the close symbol closes a tab, and overflow gives access to tabs beyond the visible strip. Closing the fixture tab returned to the preceding working Contact Sheet. Tab right-click returned an accessibility error in this audit, so no tab context commands were verified. |
| Folder sidebar | Search my Mac · Favorites · Navigator · Tasks | Search is the Mac search entry point. Favorites supplies shortcuts, Navigator exposes folders and mounted volumes, and Tasks displays operations. Folder actions distinguish opening the folder alone from opening it with subfolders. The header controls order folder lists, and disclosures expand nodes. |
| Tool group | Selection or Loupe · thumbnail size slider | Selection supports click and modifier selection. With Loupe active, click and hold a thumbnail to see a magnified area and move the pointer to inspect another area. The slider controls thumbnail size, with a size of 7 observed. |
| Sort | Capture Time · Modification Time · Filename · Color Class · Rating · Arrangement · custom slots 1–10 · Edit Custom · Reverse | Reorders the sheet, independently of selection. **Edit Custom** opened a dialog with a named slot, variable-based primary and optional secondary keys, reverse-secondary option, examples and Variables picker. The live slots used type, serial, tag plus color class, file size, sound, crop, width, height, lens and ISO. |
| Scope | All · Selected · Tagged · Untagged | Scope changes which cards are visible. After tagging one fixture, choosing Tagged displayed one tagged image, with the underlying eight-file count still present. All returned to the broad scope. Independent rating/class filters can still narrow a sheet whose scope reads All. |
| Filter strips | Enable checkbox plus individual rating 0–5 and color-class segments, including no color | Changes visibility by rating or label. Right-click on a segment exposes **Set as default**, **Restore default values**, **Turn all On**, **Turn all Off**, **Turn On all but [segment]** and **Turn Off all but [segment]**. The right-click menu named the clicked rating or color. |
| Grid | Card, background, range or toggle click | Clicking a card selected the test frame. Shift-click extended a selection across adjacent frames, verified as two selected. The installed Settings page assigns Command-click to toggle and Shift-click to extend. Clicking unused grid space cleared the selection. Right-clicking blank grid space produced no accessible context menu in the test. |
| Individual card | Filename, rating/class strip, tag checkbox, orientation and other status indicators | The card makes per-frame decisions visible in the grid. Hover controls for Preview, Metadata Info and rotation are documented. A right-click in the test card's rating/class label region produced the direct **Color Class** menu including **Select similar photos**. The rating and color class are separate attributes. |
| Grid to Preview | Double-click image or Image → Preview | Double-click opened a dedicated Preview. Running Image → Preview with two selected frames opened a Preview that reported **1 of 2**. The configured double-click action can be inverted with its Option-double-click counterpart. |
| Drag | Arrangement versus moving between folders | Camera Bits documents dragging within the sheet to arrange images and dragging onto a sidebar folder to move files. Option-drag onto a folder copies, while Shift-drag opens Copy Options. These file operations came from the manual in this audit. |

[Contact Sheet documentation](https://docs.camerabits.com/support/solutions/folders/48000242472) · [Modifier-key behaviors](https://docs.camerabits.com/support/solutions/articles/48001131428-the-modifier-key)

### Context menus

| Target | Observed commands and scope |
| --- | --- |
| Thumbnail surface, singleton | **Image Info** submenu, **Color Class** with eight labels/None/Select similar photos, **Rating** with five ratings/None/Select similar photos, **Apply Metadata Template**, conditional **Metadata (IPTC) Snapshot → Take**, **Edit photo**, **Edit photo with** (locally Photoshop), **Rename photo**, **Copy/Move photo**, **Delete photo**, **Save photo as**, **Send photo via email**, **FTP As**, **Upload**, **Share via AirDrop**, **Reveal in Finder**, **Reveal in context** (disabled in folder sheet), and **Set GPS Coordinates**. Opening a context menu on an unselected fixture left the selection count at zero, so a contextual target can exist without a selection. |
| Thumbnail inside a multi-selection | The menu still offered singular **Edit photo** and **Edit photo with**, plus **Edit selected photos** and its editor submenu. Rename, Copy/Move, Delete, Save As and Email explicitly named the selected photos. FTP used plural **FTP Photos As**, AirDrop used **Share previews via AirDrop**, and the remaining common actions were present. Inspect the action label to distinguish the clicked frame from the selected set. |
| Image Info submenu | Date, time, latitude, longitude, camera model, serial, firmware, frame, focal length, ISO, aperture, shutter, exposure and flash compensation, exposure program, focus mode, white balance, ICC profile, contrast, sharpening and quality. The synthetic JPEG exposed only relevant populated values. |
| Navigator folder | **Color Label** (None, Red, Orange, Yellow, Green, Blue, Purple, Gray), **New folder inside this folder**, **Add to Favorites**, **Reveal in Finder**, **Open in new Contact Sheet**, **Open in current Contact Sheet**, **Open Folder and Subfolders in new Contact Sheet**, **Open Folder and Subfolders replacing Contact Sheet**, **Copy selected items here**, **Move selected items here**, **Refresh**, **Eject**, **Unmount**, **Preferences**. Eject and Unmount were disabled for the tested folder. The Finder folder label is separate from photo color classes. |
| Favorites folder | Same folder-color submenu, **Remove**, **New folder inside this folder**, **Reveal in Finder**, both ordinary open locations, both recursive open locations, **Copy selected items here**, **Move selected items here**, **Rename**, **Refresh**, **Preferences**. On a different Favorite the menu exposed only **Remove** and **Preferences**, showing that target state changes the available actions. |
| Preview image | **Image Info**, **Color Class**, **Rating**, **Crop → Settings** with no active crop, **Apply Metadata Template**, **Metadata (IPTC) Snapshot → Take** where offered, **Edit photo**, **Edit photo with**, **Edit photo caption**, **Rotate photo CCW/CW**, **Rename photo**, **Copy/Move photo**, **Delete photo**, **Save photo as**, **Send photo via email**, **FTP As**, **Upload**, and **Reveal in Finder** were recorded. Preview's rating and class menus lacked the Contact Sheet’s **Select similar photos** action. |

Some labels use an ellipsis to indicate a dialog. Several alternate commands can reuse settings or skip a warning. On this installation the Files setting **Never warn when deleting photos** was checked. No delete command was invoked during inspection. [Modifier-key behaviors](https://docs.camerabits.com/support/solutions/articles/48001131428-the-modifier-key) · [Edit and selection behaviors](05-documented-behaviors-and-shortcuts.md)

## Preview

The window title identifies file, dimensions, size, displayed magnification and position within the active review set. The large viewing area is supported by the bottom filmstrip, a rating strip, tag and class controls, and a sidebar containing **Info**, **Crop**, **Zoom**, **Histogram**, **Highlights & Shadows**, and **Tasks**. **Show All Thumbnails** and **Show Selected Thumbnails** choose filmstrip scope. Info has font sizing and height controls. The properties are available during visual review.

| Control | Behavior and observed feedback |
| --- | --- |
| Left/Right | Changed the active frame, filmstrip focus and position in the title. The filmstrip is a direct click target for locating a frame. |
| Tag | Pressing **T** tagged the active fixture and advanced from frame 1 to frame 2, consistent with the installed auto-advance setting. Returning to the sheet allowed the tagged subset to be isolated. |
| Zoom | Pressing **Z** toggled between fit and selected zoom factor. On a 640×960 JPEG, the window title moved between 219% fit and 100% ZOOM. The checkbox and slider expose the same state, with **=** and **−** for step changes and **L** for locked scrolling where applicable. |
| Compare | The installed shortcut editor identifies **Tab** as **Toggle Preview Panes** and **G** as **Mirror Preview to Second pane**. Pressing G from the tested single-pane Preview did not visibly switch layouts in the accessible state. Camera Bits documents **O**, **H**, and **V** as layout controls for single and paired comparison. Its guides use different labels for **G**. [Installed shortcut list and source comparison](04-settings-map.md#12-keyboard-shortcuts) |
| Crop | **C** activated the crop tool, and the accessible tools list also showed **X**. **Full** makes a full-size crop, **Clear** removes it, **Copy/Paste** transfers the crop, and **View cropped image** switches the preview. Crop Settings opened Normal/Constrained, width × height, shield and opacity, grid overlay, center crosshair and fine rotation-grid controls. No crop was written in this pass. |
| Inspection panes | Histogram shows channel distribution. Highlights & Shadows provides clipping overlays when enabled. Info exposes configurable EXIF/metadata text, and Tasks offers operation progress. |
| Edit photo caption | Right-click menu opened the selected frame's Metadata Info dialog for captioning. **I** is the installed Preview shortcut for the same editor. |
| Close | Closing Preview returns to the sheet. In the installed profile a single selection can synchronize to the review frame. In Preview, Contact Sheet-specific View commands were disabled, while **Hide Toolbar** and **Customize Toolbar** were available. |

[Preview documentation](https://docs.camerabits.com/support/solutions/folders/48000242472) · [Official macOS shortcut reference](https://docs.camerabits.com/support/solutions/articles/48000317772-keyboard-shortcuts-macos)

## Menu bar inventory

Every top-level menu was opened. The following lists the visible branches in the standard Contact Sheet on this build. Interface labels are condensed where the same family uses singular, plural, ordinary, and alternate forms. Commands with durable effects are described without executing them.

### Photo Mechanic

| Menu item | Result |
| --- | --- |
| About Photo Mechanic | Opens license/version dialog with **OK** and **Credits**. Confirmed 2026.6 build 9175. |
| Settings… | Opens the twelve-page preferences window. See the [live Settings map](04-settings-map.md). |
| Services | Observed macOS groups **Development**, **General** and **Shortcuts**. Entries were **Activity Monitor**, **Allocations & Leaks**, **File Activity**, **System Trace**, **Time Profile Active Application**, **Time Profile App Under Mouse**, **Time Profile Entire System**, **Toggle Instruments Recording**, **DNS Cache Flush**, **Hide my Email**, **Music Upload**, **New Drafts Project**, **Open WebUI**, **Social Photos**, and **Services Settings…**. These entries are supplied by the host. |
| Hide Photo Mechanic · Hide Others · Show All | Standard macOS visibility operations. |
| Quit Photo Mechanic · Quit and Keep Windows | Quit the application, with macOS offering a window-preservation alternate. |

### File

| Menu item | Result |
| --- | --- |
| New Window · New Contact Sheet Tab | Creates a top-level window or a tab in the current window. |
| Open Contact Sheet · Open Recent → recent folders, Clear Menu | Choose a folder in a macOS picker or reopen a recently loaded Contact Sheet. The picker opened the fixture as another tab. Clear Menu changes recent history. |
| Close Window · Close All · Close Contact Sheet Tab · Close Other Contact Sheet Tabs | Close the indicated window or tabs. **Close Contact Sheet Tab** restored focus to the preceding tab when used on the test. |
| Ingest · Ingest From Selection · Live Ingest | Open normal transfer options, enter ingest using a selected set as the source, or configure watched-folder ingestion respectively. |
| Live Slide Show · Live Slide Show (with prior settings) | Configure or start playback from a watched folder with the retained configuration. |
| Remember Folders as a Favorite | Save the folder set behind a Contact Sheet as a reusable Favorite when eligible. |
| Rename Photos · Rename Photos (with prior settings) | Show a filename pattern and evaluated proposed names, or use the retained pattern. |
| Copy/Move Photos · Copy/Move Photos (with prior settings) | Copy or move the selected files with destination, filename and metadata rules, optionally reusing settings. Scope and prior Move/Overwrite settings matter. |
| Delete Photos · Delete Photos (force) | Remove selected files subject to Trash behavior and warning settings. The alternate can bypass the usual warning. |
| Save Photos as · Save Photos as (with prior settings) | Write derivative photos in a chosen output format and processing recipe or reuse the retained configuration. |
| Burn Photos to Disc · Burn Photos to Disc (with prior settings) | Legacy disc output. Availability depends on Settings and relevant hardware. |
| Send Photos via email | Prepare selected images as email attachments using delivery settings and the supported mail handoff. |
| FTP Photos as · FTP Photos as (with prior settings) · Upload · Upload (with prior settings) | FTP or uploader-template transmission, with the relevant settings dialog or its retained settings. |
| Export | Writes a template-driven package, such as an HTML presentation. |
| Import GPS Coordinates | Match timestamps in selected photographs to GPS log coordinates. |
| Page Setup · Print | Configure the print job and print selected photographs or a contact-sheet layout. |

### Edit

| Menu item | Result |
| --- | --- |
| Undo · Redo · Cut · Copy · Paste · Clear | Standard context-dependent commands. Availability depends on focus and supported action history. |
| Take Metadata (IPTC) Snapshot · Paste Metadata (IPTC) Snapshot | Capture an image's metadata for reuse, then paste selected content to target photos. The tools can appear in a contextual submenu. |
| Clear Transferred | Clear transferred markers in the applicable context. It is distinct from dealing with the destination files. |
| Find · Find and Replace · Spotlight Search | Search the current working set, replace matched filename/metadata text, or search the Mac index. Find's scope and selected fields matter. |
| Select All · Deselect All · Select Tagged · Select Rotated · Select Cropped · Select Transferred · Select Photos with Audio · Select Photos with GPS | Build or clear a selection using the named test. Toolbar visibility filtering and selection-building are separate actions. |
| Select Color Class → Red, Orange, Yellow, Green, Blue, Pink, Purple, Trash, Any, None | Select existing matches by class. The label names reflect class settings. |
| Select Rating → 5 Stars through 1 Star, Any, Unrated | Select existing matches by rating. |
| Select RAW Photos · Select Date Range · Select Others (invert) | Select by format or capture-date range, or invert the current selection. Some states disable these items. |
| Load Selection · Load Selection (skip report) · Save Selection | Persist/reload a reusable selection and choose whether to see the load report. |
| Settings → Set Autocomplete · Set Code Replacements · Reload Code Replacements · Set GPS Home · Set Info Text · Set Sequence Variable · Set User/Client Variables | Configure reusable data and rules for writing, display, naming and job context. These are distinct from the twelve application preference pages. |
| Spelling → Spelling · Check Spelling · Check Spelling As You Type | Text-entry controls where supported. |
| AutoFill → Contact · Passwords · Credit Card · Start Dictation · Emoji & Symbols | macOS text-service entries. |

### Image

| Menu item | Result |
| --- | --- |
| Metadata (IPTC) Template · Apply Metadata (IPTC) Template to Photos | Edit the reusable template or apply it to the current scope. |
| Keywords Panel · Structured Keywords Panel | Open flat keyword management or hierarchical vocabularies, synonyms, paths and collections. |
| Rotate Photos CCW/CW · Mirror Photos Horizontally/Vertically | Change orientation for selected images. Tools → Apply Rotation to JPEGs is a separate operation for making soft rotations display consistently elsewhere. |
| Tag Photos · Untag Photos | Assign or remove the independent binary flag. Tag was exercised on a fixture and verified through the Tagged view. |
| Set Color Class of Photos → Red, Orange, Yellow, Green, Blue, Pink, Purple, Trash, None | Write the chosen class to targets. **Trash** in this submenu is a label. |
| Set Rating of Photos → 5 Stars through 1 Star, Unrated | Write the chosen rating to targets. |
| Set GPS Coordinates | Open a coordinate/location editor for the selected photos. |
| Preview | Open the frame or selected set in the large review window. |
| Edit Photos · Edit Photos (force) · Edit Photos with → configured editors | Hand off files to editors. Defaults, file-type overrides, RAW+JPEG choice and bulk-open limits come from Launching settings. |
| Send Photos to Droplet → configured droplet list and Refresh Droplets | Route images to Photoshop Droplets configured on disk. The submenu showed Refresh Droplets in this profile. |
| Slide Show · Slide Show (with prior settings) | Configure or run a slideshow for the working photographs. |

### View

| Menu item | Result |
| --- | --- |
| Combined Images | Toggle whether a matching RAW+JPEG pair occupies a single card. |
| Unknown Files as Proxies | Include unsupported files as proxy entries where allowed. |
| All · Selected · Tagged · Untagged | Set the Contact Sheet's working view scope. |
| Ratings → 1 or more Stars through 4 or more Stars, 5 Stars only, All | Show a rating threshold or all ratings. |
| Color Classes → None · 1 Red · 2 Orange · 3 Yellow · 4 Green · 5 Blue · 6 Pink · 7 Purple · 8 Trash · All | Show the chosen color classes. Toolbar swatches provide finer combination controls. |
| Refresh · Rescan | Refresh updates the display after changes to tags or selection. Rescan checks the folder for new files and metadata changed outside Photo Mechanic. [View Menu](https://docs.camerabits.com/support/solutions/articles/48001282952-view-menu) |
| Make Arrangement | Save the current thumbnail order as an arrangement that can be manually reordered. |
| Show Info Tooltips | Toggle informational hover content. |
| Cursor mode → Selection, Loupe | Switch the Contact Sheet pointer tool. |
| Enter Full Screen · Restore Sidebar · Show/Hide Toolbar · Customize Toolbar | Window, sidebar and toolbar chrome. The latter two were disabled in the standard Contact Sheet and available in Preview. |

### Tools

| Menu item | Result |
| --- | --- |
| Adjust Capture Dates and Times | Set a relative offset or an absolute capture time, optionally updating file creation time. |
| Change Resolution | Updates an existing resolution tag/resource such as pixels per inch. The dialog describes an update that leaves image pixels intact. |
| Convert RAW to DNG | Uses a separately installed Adobe DNG Converter. The dialog exposes compressed/linear DNG, original RAW embedding, preview size and destination. |
| Convert IPTC Text Encodings | Interpret existing legacy IPTC using one encoding and convert to another. |
| Remap → Color Class to Rating · Rating to Color Class | Translate one classification dimension to another. |
| Update IPTC/XMP | Rewrite metadata according to application preferences, with explicit source member for RAW+JPEG. |
| Apply Rotation to JPEGs · Apply Rotation to JPEGs (with prior settings) | Physically applies existing soft rotation to eligible JPEGs for other applications. |
| Trim Data After End of JPEGs · Trim Data After End of JPEGs (skip confirmation) | Clean trailing JPEG data. The alternate bypasses confirmation. |
| Embed ICC Profile into Photos | Choose built-in/custom profile and whether to replace existing profiles. |
| Extract JPEG Previews from RAW Photos | Write the JPEG embedded in a supported RAW, with optional IPTC/XMP, ICC profile, EXIF or Photo Mechanic markings. |
| Delete Metadata | Permanently remove selected metadata groups. The dialog warns about irreversibility and notes that RAW EXIF cannot be deleted this way. |
| Mask/Unmask | Mask or restore supported metadata groups, subject to format-specific limits. |
| Remove Crops · Remove Crops (skip confirmation) | Clear existing soft-crop instructions with the ordinary or no-confirmation path. |
| Revert TIFF-based RAW to Original | Restore supported TIFF-based RAW structures where the operation is available. |
| Reverse Geocode | Derive location names from stored coordinates using the geocoding subsystem. |

### Window and Help

| Menu | Menu item | Result |
| --- | --- | --- |
| Window | Fill · Center · Move & Resize · Full Screen Tile · Minimize · Minimize All · Bring All to Front · Arrange in Front · Remove Window from Set | macOS window management. **Move & Resize → Halves** showed Left, Right, Top, Bottom. **Quarters** showed Top Left, Top Right, Bottom Left, Bottom Right. **Arrange** showed Left & Right, Left & Quarters, Right & Left, Right & Quarters, Top & Bottom, Top & Quarters, Bottom & Top, Bottom & Quarters, and Quarters. **Return to Previous Size** was disabled. **Full Screen Tile** showed Left of Screen and Right of Screen. Remove Window from Set was disabled in the captured state. |
| Window | Select Next Tab · Select Previous Tab · Ingest Tasks · named windows | Switch tabs, show the transfer task/activity window, or focus an open window. |
| Help | Photo Mechanic Online Manual · Photo Mechanic Support Forum · Tip of the Day | Vendor help and onboarding. |
| Help | Licensing → Deactivate this Computer | License control. Menu item observed only. |
| Help | Software Updates · Reveal Support Data · Edit Debug Settings · Download Team Help Client application | Update and support tools. Debug Settings was disabled in the captured state. |

[Camera Bits menu reference](https://docs.camerabits.com/support/solutions/folders/48000703508) · [Official macOS shortcut list](https://docs.camerabits.com/support/solutions/articles/48000317772-keyboard-shortcuts-macos)

## Dialog behaviors observed live

Most of these dialogs were opened on the fixture and closed at the review stage. Labels such as **Copy**, **Rename**, **Save**, **Upload**, **Start**, **Convert**, **Update** and **Import** indicate the point where the corresponding operation would start. Some windows remember recipes or have a separate button that closes and saves options.

| Dialog | Observed controls and consequences |
| --- | --- |
| Metadata (IPTC) Info | Opens for one image. Caption, caption writer, alt text, extended description, headline/event, title/object, categories, keywords, location, byline, credit, source, date/time, copyright, creator identity and licensors were visible in the configured form. Field menus support recent values or editing options. **Apply Metadata Template**, **Clear**, **Load**, **Save** (template file), **Variables**, **Job**, and sound controls flank the editor. **Previous/Next Photo** can advance without saving. **Save** to previous, **Save & →**, **Save, Upload & →**, **OK**, and **Cancel** have distinct save and navigation consequences. |
| Metadata (IPTC) Template | Editable fields have inclusion checkboxes. Some fields expose append/replacement behavior. The dialog gives access to date source, Variables, Job and Sequence, template loading/saving, and explicit **Apply Template to Selected**. The template form also showed creator contact and rights sections. |
| Keywords | Add, Delete and Change list entries, Load from Master, Add to Master, snapshot a list, choose append/replace behavior, apply keywords to selected photos. Empty selection/state disabled some buttons. |
| Structured Keywords | Find/Next/Previous with exact match, configure the double-click action and synonyms scope, select keyword destination, load/merge/save a hierarchy, build a keyword collection, and apply the path, leaf keyword or collection. Separator, reverse-path and sort controls affect the applied string. **Load** replaces the working hierarchy. **Merge** combines it. |
| Find / Find and Replace | Text matching, scope, case sensitivity, filename and metadata switches, individual metadata-field selectors and a separate Replace action. Fields are disabled when metadata searching is off. |
| Rename Photos | Pattern with variables, sequence toggle and editor, contextual Job data, exact sample output and selected count. Existing pattern and sequence were visible when it opened, which matters for the prior-settings variant. |
| Copy Options | Apply Metadata Template, move/delete originals, rename, RAW+JPEG handling, copy WAV, open destination sheet, original folder/subfolder/fixed folder/always choose destination, overwrite and options for clearing Move or Overwrite next time. The Copy button is the action boundary. |
| Ingest | Source disks/folders/selection, rescan/unmount, incremental and automatic modes, primary/secondary roots, folder structure and naming, metadata template, rename/sequence, evaluated destination, copy controls and Contact Sheet opening policy. Separate unmount and erase checkboxes make completion policy explicit. |
| Live Ingest | Watched source folders, primary/secondary/tertiary destination selection, folder structure, folder/filename rules, metadata, sequence, preview opening and JPEG/RAW stability waits. The dialog says transferred source files are deleted after successful copying. It offers **Close** to save settings, **Cancel** and **Start**. |
| Ingest Tasks | Tasks list, task messages, Stop, Clean up, show-on-start setting and completion behavior. An empty task list disabled Stop. |
| Save As | JPEG/TIFF/PSD/WebP, quality and byte limit where applicable, crop application, scale mode, resolution, sRGB and sharpening, RAW+JPEG member and RAW preview selection, EXIF, optional template, WAV, rename and watermark. A small synthetic JPEG showed a calculated output size beside the quality controls. |
| File Uploader | A configured template opened fields for destination/account, duplicate strategy, path, and original files versus JPEG/WebP derivatives. The observed S3 template also had controls for region and creating a bucket. These are provider-specific and were inspected from the initial dialog without fetching or transmitting files. |
| Exporter | Template-driven controls for page/title, margins, rows, columns, page counts, background, captions and links. Template fields support variables. Different templates may expose different settings. |
| Slide Show / Live Slide Show | Static playback exposes on-image text variables, type and speed of transitions, crop, loop, shuffle, keyboard edits and background. The live variant chooses a watched folder, display timing, restart point, idle redisplay and behavior when switching apps. |
| Import GPS Coordinates | Add GPX/NMEA logs, plot them, inspect source timestamps/coordinates, offset capture time, select a maximum time difference, and choose whether to overwrite coordinates. |
| Maintenance dialogs | Opened **Adjust Capture Dates and Times**, **Change Resolution**, **Convert RAW to DNG**, **Convert IPTC Text Encodings**, **Update IPTC/XMP**, **Apply Rotation to JPEGs**, **Embed ICC Profile**, **Extract JPEG Previews from RAW**, **Delete Metadata**, and **Mask/Unmask**. Their modal copy and choices confirmed the distinctions listed under Tools. |

## Coverage limits

All eight top-level menus and twelve main Settings pages were inspected. The audit exercised a representative subset of non-destructive control behavior on generated JPEGs. This inventory covers the live standard macOS profile and adds documented behavior for conditional commands. No attached camera-card transfer, deletion, editor launch, account change, support action, conversion, upload, email, printing, disc burn, or Plus catalog action was executed. Nested platform services, every uploader template, camera-specific RAW workflows, and tab right-click behavior remain outside live verification. The [companion manual map](05-documented-behaviors-and-shortcuts.md) provides source-backed behavior for many conditional areas.
