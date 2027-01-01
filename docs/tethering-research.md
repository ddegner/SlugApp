# Tethered review and card ingest

**Research and proposal · 25 December 2026**

**Review small JPEGs as they arrive, then apply saved marks when Slug ingests the card.** Keep the camera filename through review. Give the originals their final names once, during Ingest. I recommend building the connection between the two folders first. That would also work when someone else collected the JPEGs or the laptop was asleep during the shoot.

[Industry practice](#how-photographers-tether) · [Camera setup](#camera-setup-to-try) · [Current Slug workflow](#what-works-in-slug-today) · [File tests](#what-the-files-showed) · [Proposed changes](#proposal-for-slug)

## Findings

### How photographers tether

The right workflow depends on where the original first lands and who needs it during the shoot.

| Workflow | How it works | When to use it |
| --- | --- | --- |
| Direct capture | Connect a supported camera, usually over USB, to a session on the computer. Set the destination, naming and look before shooting. Inspect frames at full size and back up the session while shooting. [Capture One](https://support.captureone.com/hc/en-us/articles/360002549137-Tethered-capture-overview) · [On-set digital technician workflow](https://tethertools.com/blog/inside-the-digital-techs-workflow-what-it-takes-to-keep-a-shoot-running/) | A studio crew needs critical focus, full-resolution edits or files for a client immediately. If the computer receives the masters, name them on arrival and avoid ingesting duplicates. [Card recording depends on the camera and settings.](https://support.captureone.com/hc/en-us/articles/15108145393565-Saving-to-Memory-Card-and-Capture-One) |
| Watched folder | Camera software or a network receiver delivers files. [Lightroom Classic Auto Import](https://helpx.adobe.com/lightroom-classic/desktop/import-photos/import-photos-automatically.html) moves and optionally renames them. [Photo Mechanic Live Ingest](https://docs.camerabits.com/support/solutions/articles/48000341503-live-ingest) monitors folders, waits for stable files and can copy, name and apply metadata at multiple destinations. | Another tool already handles camera control or Wi-Fi, Ethernet or FTP transfer. [The NFL’s photo desk](https://www.imaging-resource.com/news/five-questions-with-an-nfl-photographer/) describes camera-to-editor FTP in production. |
| Review now, originals later | Camera Bits [explicitly recommends](https://docs.camerabits.com/support/solutions/articles/48000341503-live-ingest) sending only JPEGs for speed, rating them, then bringing in the RAWs by card. The photographer puts matching names together, combines the pairs and runs Update IPTC/XMP from the JPEG. | The photographer wants to keep moving, make selects on set and use a card reader for the large files. This is the closest precedent for Slug. |

Capture One’s [RAW + JPEG pairing](https://support.captureone.com/hc/en-us/articles/30110560619165-Pairing-RAW-and-JPG-files-in-Capture-One) coordinates names. If the selects were made in Capture One, use **Image → Sync Metadata** to make the ratings and labels available in XMP. Its [fast wireless mode for supported Canon cameras](https://support.captureone.com/hc/en-us/articles/35841313187357-2nd-Gen-Wireless-Tethering-for-Canon) carries edits from a small RAW to a full RAW arriving in the background. That automatic replacement does not extend to a later manual import from a card.

### Camera setup to try

Use a fresh, writable APFS review folder per shoot, with a separate folder or camera prefix per body. Preserve camera names, prevent overwrites and check a burst against the actual card before a job. A small JPEG is useful for judging expression and composition. Check critical focus on a full-resolution file. The review folder is no backup of the RAWs.

| Example | Documented settings |
| --- | --- |
| Sony α1 II | For [remote shooting](https://helpguide.sony.net/ilc/2440/v1/en/contents/201h_remote_shoot_setting.html) use RAW & JPEG, **Dest.+Camera**, **JPEG Only** and try **2M**. For [FTP](https://helpguide.sony.net/di/ftp_2440/v1/en/contents/target_file_setting.html) use the separate **JPEG & HEIF** transfer target. [Write Serial Number](https://helpguide.sony.net/ilc/2440/v1/en/contents/0601P_write_serial_number.html) is [off by default](https://helpguide.sony.net/ilc/2440/v1/en/contents/231h_default_value_list_shooting_ilc2440.html). |
| Nikon NX Tether | Choose [Computer + Card](https://nikonimglib.com/nx_tether/onlinehelp/en/02_choose_a_destination_7.html) and [Upload JPEG/HEIF Only to Computer](https://nikonimglib.com/nx_tether/onlinehelp/en/02_image_settings_8.html) with RAW + JPEG on supported cameras. |
| Canon EOS R5 Mark II | [Automatic FTP transfer](https://cam.start.canon/en/C017/manual/html/UG-06_Network_0060.html) supports JPEG only with RAW+JPEG. The camera can resend after a disconnect and can suffix duplicate names. Test those cases with the receiver. |

If the capture app must rename, include the original name in its pattern. Capture One 16.9 on Mac added [Source Filename](https://support.captureone.com/hc/en-us/articles/39723944605725-Capture-One-16-9-release-notes) for this purpose. It needs a card and camera support to supply the camera name. Check the first actual file. A computer counter can diverge on the first missed frame.

### What works in Slug today

- Open the receiving folder as a Contact Sheet. [Folder events](../Sources/FrameReviewCore/FolderEvents.swift) drive refreshes. The [new-photo count](../Sources/FrameReviewApp/AppShell/WorkspaceView.swift) and **Jump to Newest Photo** let the photographer decide when to move. On a writable copy, **T** saves a tag. Stars and colors are also saved. The gray selection is temporary.
- For a manual test, use a separate working folder containing verified copies of the matching RAW and a JPEG with embedded marks, both with the same base name. Select the pairs and choose **Metadata → Import Metadata from Paired JPEG…**. Review every changed field. **Overwrite from JPEG** can also bring across captions, credits and keywords. Keep original card JPEGs separate from review JPEGs with identical names. [User guide](guide.md#dates-and-metadata-in-the-files) · [Import planner](../Sources/FrameReviewCore/XMPStore.swift)
- That command reads an already paired JPEG. [Ingest](../Sources/FrameReviewApp/Transfers/Ingest.swift) can name, apply a template and verify one or two destinations. There is no command to apply marks from a separate review folder during card ingest.

### What the files showed

On macOS 27.2.1, I used the existing Slug core library and disposable copies of Photography Blog sample 01 for each body. I compared [camera facts](../Sources/FrameReviewCore/CaptureImageFacts.swift), [original capture time](../Sources/FrameReviewCore/PhotoLibrary.swift) and ImageIO’s EXIF ImageUniqueID. The filenames are the publisher’s. These were full-size samples, outside the camera transfer software.

| JPEG and RAW samples | Original time on both files, including fractional seconds | Body serial visible to Slug | ImageUniqueID visible to ImageIO |
| --- | --- | --- | --- |
| Sony α1 II [JPEG](https://img.photographyblog.com/reviews/sony_a1_ii/sample_images/sony_a1_ii_01.jpg) · [ARW](https://img.photographyblog.com/reviews/sony_a1_ii/sample_images/sony_a1_ii_01.arw) | 15:48:35.667 | Neither | Neither |
| Nikon Z8 [JPEG](https://img.photographyblog.com/reviews/nikon_z8/sample_images/nikon_z8_01.jpg) · [NEF](https://img.photographyblog.com/reviews/nikon_z8/sample_images/nikon_z8_01.nef) | 13:34:44.95 | Same on both | Neither |
| Canon EOS R5 Mark II [JPEG](https://img.photographyblog.com/reviews/canon_eos_r5_mark_ii/sample_images/canon_eos_r5_mark_ii_01.jpg) · [CR3](https://img.photographyblog.com/reviews/canon_eos_r5_mark_ii/sample_images/canon_eos_r5_mark_ii_01.cr3) | 15:42:53.21 | Same on both | Neither |

**Transfer volume.** The three full-size JPEGs totaled 41.0 MB, about 27% of the 151.1 MB for the three RAWs. These sizes describe the data crossing the tether. Total time to finish the assignment also includes the later card ingest.

**Identity.** Dates and UTC offsets also agreed within each pair. The Canon exposure times differed slightly in floating-point representation. Exact shutter-speed equality would have rejected that pair.

**Paired import.** I saved a tag, five stars and green on each JPEG copy. All three RAWs read as rating zero. **Fill Missing Fields** offered tag and color only. **Overwrite from JPEG** offered all three, and reopening each XMP confirmed the marks. The import left the RAW and already marked JPEG byte-for-byte unchanged.

**Separate folders.** A temporary test gave all three captures the base name `IMG_0001` in separate folders, saved different ratings and colors, then read the simulated cards in reverse order. The test matched name, model, original timestamp and available serial, then supplied the resulting marks to Slug’s [Ingest worker](../Sources/FrameReviewCore/FileOperationPlanning.swift). One run used RAWs alone, the other RAW+JPEG. Both completed with new names.

All six XMP sidecars and all three output JPEGs had the expected marks and assignment caption. An independent XML parser confirmed the sidecar values. The review caption stayed out. Source files and RAW bytes were unchanged. This checks the write path. Three distinct cameras cannot establish a reliable match rate for bursts or reduced JPEGs.

## Proposal for Slug

### Apply marks from a folder during Ingest

1. **Shoot and review.** Let the transfer app handle the connection. Use Slug’s current Contact Sheet. Mark JPEGs as they arrive. If the receiver can rewrite finished files, work on separate review copies so a resend cannot erase a decision.
2. **Insert the card.** In Ingest, choose **Apply marks from…** and point to the review folder. Offer the open Contact Sheet by name. Let the photographer choose Tags, Stars and Color Labels. Wait for accepted saves and read saved marks from the images and their owned sidecars. This must also work after quitting and reopening Slug.
3. **Review the exceptions.** For example, *60 marked · 57 matched · 2 missing on this card · 1 ambiguous*. Show both thumbnails and camera details for uncertain matches. Resolve them or explicitly limit the transfer to confirmed matches. Keep unmatched marks available for the next card. Show card frames without previews separately.
4. **Press Start.** Ingest all eligible card photos by default. Apply the chosen marks only to confirmed matches, then use the normal naming, metadata and verification plan. For example, a tagged `DSC04217.JPG` can yield `20261225_game_00037.ARW` and `20261225_game_00037.xmp`. Keep the review JPEG out of the archive. A card JPEG stays with its RAW. Report how many marks reached each destination.
5. **Review the originals.** Filter by tag or rating in the destination Contact Sheet. An optional **Copy marked photos first** setting could make selects available sooner while still copying every original. Allocate final names before changing copy order.

### Rules that prevent a wrong select

- **Match before naming.** Within the chosen shoot, require a unique one-to-one match using the original stem, camera model and original EXIF date and time with available fractions and offset. Compare body serials when available. Without a serial, require a confirmed single-body folder or camera prefix and enough time precision to distinguish the shot. Send missing, conflicting or duplicate evidence to review. Never infer a match from arrival order, nearest time, file creation date or a filename alone.
- **Transfer only the decisions requested.** Propose positive tags, nonzero stars and nonempty colors. Show zero-to-five as a change. Protect existing nonzero ratings, different labels and explicit clears unless replacement is chosen. Preserve unrelated fields, including each photo’s caption and the assignment template. Expose template conflicts before Start. Use Slug’s existing [metadata destinations](design-reference.md#make-the-edit-portable-and-explicit). [XMP rating and label](https://developer.adobe.com/xmp/docs/xmp-namespaces/xmp/) are portable fields. Slug’s [tag](../Sources/FrameReviewMetadata/IPTCFields.swift) uses the Photo Mechanic namespace.
- **Keep the card authoritative.** A proof never counts as an ingested original. Resolve matches before filtering [previously ingested captures](../Sources/FrameReviewCore/IngestSourceHistory.swift) so the preview can explain skips. Freeze the approved marks at Start. Later edits to a proof need an explicit command to update existing originals. Preserve normal Stop, Continue, verification and Undo behavior.

### What to build next

First extend [Ingest planning](../Sources/FrameReviewApp/Transfers/Ingest.swift) to merge a per-photo marks patch with the checked template before creating [PhotoCopyMetadata](../Sources/FrameReviewCore/PhotoCopyMetadata.swift). Keep cross-folder decisions separate from [same-folder ownership](../Sources/FrameReviewMetadata/CaptureGroup.swift). Resolve each target and its reviewed values once. Use the existing writer, journal and Activity.

Also check when each new file is ready for review. Prefer a receiver that writes a temporary file and renames it when finished. For in-place transfers, wait for stability and a readable complete image, flag stalled transfers and handle retransmissions and late companions. [macOS can coalesce or drop events](https://developer.apple.com/library/archive/documentation/Darwin/Conceptual/FSEvents_ProgGuide/UsingtheFSEventsFramework/UsingtheFSEventsFramework.html). Reconcile the folder after gaps. Preserve the current photo, selection, scroll position and unfinished caption.

Add **Live Ingest** if full-resolution delivery during the shoot is important. Start and stop it explicitly, copy into a separate destination, assign one name per capture across companions and destinations, and keep the incoming folder untouched. A dedicated job must outlive the visible tab. Direct camera control, live view and remote shutter can wait until a specific shoot requires them.

### Verification

**Governing principles** — [Protect the archive, do what was commanded and protect attention](design-philosophy.md#principles-in-order-of-priority). A false match silently changes a different photograph. A missed preview must never remove an original from Ingest.

**Existing evidence** — 15 focused tests passed using the existing Swift test bundles with macOS folder events available. They covered [refresh](../Tests/FrameReviewAppTests/FolderRefreshTests.swift), [nested arrivals](../Tests/FrameReviewAppTests/FolderScopeTests.swift), [companion identity](../Tests/FrameReviewAppTests/ReviewArrangementTests.swift), [paired import](../Tests/FrameReviewCoreTests/PairedJPEGMetadataImportTests.swift), [naming](../Tests/FrameReviewAppTests/IngestWorkflowTests.swift), [planning](../Tests/FrameReviewCoreTests/IngestPlannerTests.swift) and [source history](../Tests/FrameReviewCoreTests/IngestSourceHistoryTests.swift).

**Proposed regression tests and expected results**

| Exercise | Evidence required |
| --- | --- |
| Two same-model bodies, repeated numbers, a same-second burst, dropped and out-of-order JPEGs, two cards and a renamed proof | Zero wrong marks. Account for every select. Ambiguous matches stay unresolved. Card-only frames still ingest. |
| Tag and rate, quit, reopen, ingest with new names and a caption template | Reopen both destinations independently. Verify only requested fields, zero-to-five, protected clears, full-size companions, untouched sources and Undo. |
| Slow write, temporary rename, resend and delayed companion while typing | One reviewable frame per capture, no premature write, no duplicate sequence number, no movement of focus, insertion point or selection. |
| Disconnect the card or backup, stop, reconnect, then repeat Ingest | Report verified, uncertain and remaining work. No automatic restart, duplicate import or false completion from a preview. |

**Field trial still needed.** Test the actual camera, firmware, receiver and reduced JPEG setting. Compare the same two-card assignment with direct full-file tethering and JPEG review. Measure shutter to usable preview, card insertion to first marked original, time to verified backup, manual corrections and missed or incorrect matches. Report median and 95th percentile latencies using the [assignment benchmark](verification-checklist.md#measure-a-whole-assignment). No physical tether, network timing or real card swap was tested here.
