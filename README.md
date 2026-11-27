# Frame Review

A local Apple silicon macOS app for culling photo folders, captioning selects, opening photos in an external editor, and making verified copies.

[Open the implementation plan](docs/implementation-plan.md) · [Photo Mechanic research](docs/photo-mechanic/README.md) · [Benchmarks](docs/benchmark-method.md) · [Local verification](docs/verification.md) · [Antigravity critique](docs/antigravity-review.md)

## Run

Open the installed `Build/Release/FrameReview.app` on this Mac, or open `FrameReview.xcodeproj` in Xcode 27.2 and run the **FrameReview** scheme. The app targets macOS 27 on arm64. The local build uses sandboxed folder access. Reauthorize a folder through **Open Folder** if a rebuilt app loses access to a bookmark.

The signed Nikon candidate at `Build/Release/FrameReview Nikon Candidate.app` adds embedding for verified NEF layouts. It includes decoded RAW thumbnail and Fit preview reuse after embedding, ordered creator bylines, exact fractional ratings, expanded Sony RAW embedding, and reusable caption templates for Batch Template, Copy Photos, and Ingest.

| Task | Where to start |
| --- | --- |
| Review a folder | Drag a Finder folder onto the Contact Sheet or choose **Open Folder**, then click a frame. Use the arrows to step, **Return**, **keypad Enter**, or **Space** to preview, **T** to tag or untag, and **0–5** for ratings. |
| Organize folders | Right-click a folder in the left sidebar for **Include Subfolders** or **Add to Favorites**. The Contact Sheet starts with the base folder and remembers the toggle for each folder. Use the disclosure arrows to collapse **Open Folders**, **Favorites**, or **Recent**. |
| Resume a folder | Reopen it from **Recent** or **Open Folder** to restore its sort, filters, and focused photo. A saved **Show Selected** view also restores its membership. |
| Use both windows | **⌥⌘1** brings the Contact Sheet forward. **⌥⌘2** opens 1-Up Preview. **⌥⌘3** opens Compare. In Preview, press **Esc** to close it and reveal the last photo in the Contact Sheet. Both windows share the active folder, filters, sort, focus, and selection. **⌘1** sets the first color label in Preview and is reserved for a future filter in the Contact Sheet. |
| Customize a toolbar | Bring the Contact Sheet or Preview forward and choose **View → Customize Toolbar**. Drag to reorder buttons, add or remove commands, or restore the default layout. The toolbar’s context menu offers icons and text. Toggle **View → Large Toolbar** to change the size. Each window saves its own layout and appearance. |
| Tag a batch | Select thumbnails, then choose **Tag Selected in View** or **Untag Selected in View** from **Review** or the grid’s context menu. Use the **Tagged** filter to return to your keepers. **⌘A** selects the photos in view. The footer counts visible and hidden selections separately. |
| Find by filename | Press **⌘F** from either window to search in the Contact Sheet. Find combines with the other filters and updates both windows. **Escape** closes Find and clears its text. |
| Pinch to zoom | In Contact Sheet, pinch to resize thumbnails. In Preview or Compare, pinch over a photo to move between **Fit** and **100%**. **Link Zoom** applies the same zoom change to both photos in Compare. |
| Inspect detail | **Fit** shows the whole photo. Move the zoom slider toward **100%**, or double-click an off-center detail to inspect that spot at **100%**. Drag to pan. Preview loads the original image pixels as you zoom and shows **Preview pixels** if it has to use a fallback. At 100%, one photo pixel occupies one display pixel. |
| Check an eye | Click the eye button in Preview or press **⇧⌘E**. Frame Review centers a detected eye on the largest face with a usable eye and zooms to **100%** so you can check focus. |
| Compare | Press **V** or **H** in Preview, or click **Compare** in the toolbar. Repeat to return to 1-Up with the same candidate. The reference stays pinned while the arrows change the candidate. **Link Zoom** links both zoom and pan. Turn it off to inspect each photo independently. |
| Caption | Edit IPTC/XMP in **Frame Details**. Commas separate flat keywords. Frame Review keeps unfinished drafts on this Mac so you can reopen the folder and continue. **Save** writes the sidecar. **Save & Next** moves to the next editable frame in the visible shortlist and keeps the same field ready. Press **⌘Return** while editing a field to use it. **Keep Draft** brings outside sidecar changes into your local draft. In **Batch Template**, click **Apply to N Frames** to update the visible selection. The editor shows progress and any files that need attention. |
| Reuse a template | In **Batch Template**, open the lower-left template menu and choose **Save As…** to name a draft for reuse. Load, replace, rename, or delete saved templates from the same menu. Copy Photos and Ingest let you choose a named template directly. **Save as Current** updates the separate Current Template used by existing presets. Saving the workspace from an older release can remove the new library entries and their preset references. |
| Exchange templates | From the **Batch Template** footer menu, choose **Open XMP…** to stage a Photo Mechanic template or **Export XMP…** to share its active changes. Save imported drafts by name when you need them again. |
| Apply an imported variable template | Frame Review expands supported Camera Bits variables in Caption, Headline, Copyright, and Special Instructions. These include State or Province, editorial dates, capture dates, and the original filename without its extension. Use `{city:0:UC}` to uppercase a city. The saved template keeps the original expressions. |
| Edit more metadata | Use the pencil in **Batch Template** or the Ingest job template to put IPTC/XMP fields in **Assignment** or **Saved Defaults**, or hide them. A checked field replaces the existing value. Check an empty field to clear its value. Enter keywords separated by commas and turn on **Append** to add to existing keywords. Open the footer checklist to review enabled fields, including hidden ones. [Photo Mechanic field inventory](docs/photo-mechanic/04-iptc-field-parity.md) |
| Use capture time | In Batch Template or an Ingest job template, use the field chooser to show **Date Created** and set its action to **Capture Time**. Each photo uses its own original EXIF clock from a supported JPEG, classic TIFF, HEIF, AVIF, or Canon CR3. If a clock is unavailable, the photo keeps its editorial date. |
| Set a calendar day | In the same template editor, set **Date Created** to **Fixed Date** and enter a day as **YYYY-MM-DD**. Each photo keeps its available editorial time and offset. Frame Review can use the original capture clock or file creation time when an editorial clock is unavailable. |
| Reuse today’s date | Choose **Date Created → Today** in a template you plan to reuse. Batch uses the local date when you apply it. Copy Photos and Ingest resolve the local date as they prepare a plan. Each photo keeps its available time and offset. |
| Embed metadata | Save your metadata and choose an available format under **Review → Embed Saved Metadata**. The writer updates eligible JPEG, DNG, Sony ARW, Canon CR3, and Nikon NEF files without recompressing the image and keeps their XMP sidecars. JPEG embedding also synchronizes supported edited fields in existing legacy IPTC. Nikon embedding requires a verified camera layout with a writable XMP slot. Other RAW layouts use their sidecars. [Verified formats and camera models](docs/verification.md) |
| Ingest | Choose a drive in **Ingest** or click **Add Folder**. Pin an APFS destination and use **Options** for backup, filtering, and completion settings. Mix text and variables in Job Folder and Filenames. Check **Apply Metadata** to write template fields. Use the pencil to choose a template or edit a job-specific copy. **Review Plan** shows resolved names, scope, and size. |
| Reuse the job folder slug | Enter `{datesort}_Slug` in **Job Folder** and `{datesort}_{folderslug}_{sequence}` in **Filenames**. Click **Photo Number** and enter `001` for `20261104_Slug/20261104_Slug_001.jpg`. **Folder Slug** is available in the Filenames variable menu. |
| Set the starting photo number | Click the padded value beneath **Filenames**. Enter `005` to start at 5 with three digits. **Reset** selects 1 with the same padding. `{sequence}` and `{seqn}` use that value. |
| Auto Ingest | Save an Ingest preset with your destinations, then choose **Settings → Auto Ingest → Add Card**. Review the card, source folder, and destinations before enabling it. Frame Review runs the approved rule when that card mounts while the app is open. Incremental verification skips matching copies already at the approved destinations. |
| Rename | Choose **Rename Selected** to plan new names for the visible selection and its companions. Reopen the plan if a companion appears before approval. Choose a different number or prefix if the name is already used by another capture. Use **Copy Photos** with a filename pattern when you need newly named copies. |
| Copy photos | Choose **Copy Photos** for the visible Contact Sheet selection. Use the `Edit` subfolder or choose another destination. If a copy stops, repeat the same selection, destination, and naming options. Frame Review verifies the files already there, copies what is missing, and flags files with differing contents. **After Copying** can open or reveal the result. |
| Open in an editor | Focus a photo and press **⌘E** for **Review → Open in Editor**. Choose an application the first time, or use **Review → Choose External Editor** to change it. The editor receives the original file. A paired capture opens the RAW member. |
| Read XMP in Capture One | Select the RAW variant and choose **Image → Load Metadata**. Capture One can keep a color tag on an existing variant after Frame Review clears the XMP label. Use Capture One’s **Color Tag** control to clear that variant if needed. On JPEGs, Capture One’s Urgency synchronization can supply a color tag. [Verified behavior](docs/verification.md#capture-one-color-label-readback) |
| Check a job | Click its status in the Contact Sheet or Preview footer to see verified counts, stop supported jobs, or open the job in Log. **Window → Log** (**⌘J**) opens the full history. Select a job to see recorded destinations, transfer files, or per-photo export results. |
| Quit during a transfer | Choose **Keep Working** to return to the active transfer, or **Stop and Quit** to keep the verified files. Repeat Copy Photos to finish a copy. |
| Resume ingest or rename | Open **Window → Log** and select the interrupted job. Clear the listed conflict or reconnect its folder, then choose **Resume Unfinished Files**. Complete an interrupted rename before editing or handing off its companions. If an edited primary sidecar can no longer supply the original backup bytes, reconnect the original source and resume that job. Use **Open Folder** to renew access to a review folder at the same path and keep its current tab. |

## Filesystem support

Frame Review can browse and preview supported images on mounted volumes that macOS can read, including exFAT camera cards. A Tag is a saved keeper mark you can toggle with **T**. The Contact Sheet highlight shows the current selection for a command. Frame Review stores tags in its own workspace. An ingest or copy source only needs read access.

Saving ratings, labels, or IPTC/XMP to files, embedding metadata, renaming in place, and publishing Copy Photos or Ingest outputs require writable APFS. A typical card workflow is to ingest from exFAT to an APFS work drive, then edit metadata on the work drive. Primary and backup destinations both need APFS.

## Build and test

```sh
xcodebuild -project FrameReview.xcodeproj -scheme FrameReview -configuration Release build
swift test
```

The Release app links the `FrameReviewCore` Swift package. The test suite exercises progressive folder scans, companion grouping, stale source protection, media decoding and caches, XMP round-trips, and interrupted APFS operations. Use disposable media and destination folders for additional tests.

Format smoke tests covered Sony a7 III ARW, Canon EOS R CR3, Nikon Z 6 NEF, Fujifilm X-T4 RAF, and Ricoh GR III DNG. Other camera models depend on macOS decoder support.
