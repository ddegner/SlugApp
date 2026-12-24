# Antigravity critique

**Historical review log.** The findings and recommendations below apply to the revisions reviewed. Some evidence links point to local build artifacts. For new changes, use the [feature review questions](development.md#reviewing-a-feature-change) and [current specification](design-reference.md).

## Alpha 1 workflow rollout

Antigravity completed **Slug: Alpha Code Review** with Orchestrator and Gemini 4 Neon Extra High. It reviewed `v0.1.0-alpha.1` (`789769d`) and the post-alpha workflow plan. These are the decisions for the rollout.

| Finding | Rollout decision |
| --- | --- |
| A canceled preflight could clear a newer request's progress. Copy options could also retry an offline bookmark on each edit. | Give one request ownership of progress and results. Reconnect on a destination change or an explicit action. Report grouped Copy Photos conflicts and require a fresh reviewed plan after choosing how to resolve them. |
| Launch recovery, incremental checks, and History traverse completed journal jobs on paths that need only a subset. | Profile each path with a populated old journal. Preserve reservations for unfinished jobs and use indexed queries for summaries and destination receipts. Check the required destination leases before resume. |
| A before-and-after metadata review could become stale before Apply. A blanket retry could repeat a successful append. | Freeze expected versions and scope for reviewed changes. Surface conflicts and revalidate failed targets individually on retry. Give saving the default a dedicated action. |
| Embedding into one member of a pair changes the sibling revision the next write sees. Embedded writes also drive scans. | Verify and track both members at capture scope, compare verified revisions as the job proceeds, and coalesce refresh. Test interruption and quit with verified work intact. |
| A folder-wide rescan follows self-authored XMP changes. File event delivery can also merge or lose individual paths. | Carry paths and flags, union pending changes during active work, and keep full reconciliation when event evidence is uncertain. Compare synthetic and real removable-media tests. |
| Mixed-aspect layout, mark loading, and recursive card scans may compete with the visible frame. | Time the visible result in the signed app with representative orientations, paired files, and a busy source or destination. Tune scheduling when measurement shows contention. |

The first two preflight issues were checked in the alpha source and addressed on the workflow branch. Regression coverage forces a canceled request to finish during a replacement request, and exercises edit and explicit retry with an offline remembered destination. Further rows guide the corresponding milestones.

Neon's second pass reviewed the separate transfer windows and preflight changes. The workflow now checks that an active folder picker belongs to the current draft before it accepts a selection. A pinned culling destination has a dedicated security-scoped bookmark and returns without an unrelated one-off backup. Resolving a copy conflict from the review applies only to that plan. Regression tests cover stale picker completion, authorization-list eviction, relaunch after a one-off ingest, and a second copy preserving its configured conflict policy.

### Assignment First template review

Orchestrator with Gemini 4 Neon Extra High completed a read-only review of `d4aed26` in **Slug: Alpha Code Review** (conversation `b44e4e2d-7580-4c58-8c21-57c7b1e309ce`). The reviewer recommended independent apply state, one form backed by the typed field catalog, and separate save and apply actions. It called out legacy empty replacements, zero-star ratings, unchecked invalid fixed dates, controlled vocabulary and record limits, and checking the effective patch when showing counts. The template implementation covers these paths. The batch workflow freezes sidecar versions and retries only verified unwritten targets. [Apply a batch template](implementation-plan.md#apply-a-batch-template)

Neon then completed a second review of the production diff for the first template checkpoint. It found ambiguous clear labels for location and creator contact fields, a saved template with no checked fields disappearing from transfer review, legacy blank fields that could stay unchecked on first edit, and draft values discarded when changing some operations. The follow-up uses typed field identities, shows the selected template's no-change result, and keeps dormant values while the photographer switches actions. Reloading an Ingest draft resets the form's local row editors.

### Batch change review

Orchestrator with Gemini 4 Neon Extra High completed a read-only review of `6b7ab65` in the same conversation. The review called for freezing all sidecar versions, including unsampled targets, and checking the selected folder lease, photo and companion membership, and write reservations. Its publication review distinguished a failed write before exchange from a verification or sync error after publication. It also recommended freezing the timezone and short-date locale for imported template variables, sharing the writer's metadata resolver, and preserving results for a fresh review of only verified unwritten targets.

The production review of `ceb1e25` completed in the same conversation. It flagged the modal results and unsaved-draft path, classification of a restored sidecar after an atomic exchange, and potentially different embedded caption fallback between Batch Template and Frame Details for Nikon NEF. The single-step editor displays batch failures inline. The writer reports a retryable conflict only after verifying both sides of an inverse exchange, confirming the original directory identity, and syncing the directory. A real D750 fixture now verifies that Batch Template inherits the physical Nikon XMP caption seen in Frame Details.

### Repeat Copy from disk

Orchestrator with Gemini 4 Neon Extra High reviewed `c521d3f` in the same conversation. It found that the Copy reservation exception also bypassed incomplete Ingest jobs. Copy now keeps the normal reservation check while stopped manual Copy jobs release their own reservations. The regression interrupts a paired Ingest after RAW publication and tests Copy at the source and destination boundaries.

The reviewer also flagged per-file journal commits for matching outputs and repeated hashing while checking numbered alternatives. Copy now checks all member sizes before hashing and starts with smaller companions. It commits checked, already-present files in bounded transactions, flushing before staging missing files. The optimized benchmark measured a 47% shorter numbered preview and an 83% shorter execution phase for 3,000 already-present files, with execution-time version checks retained. [Method and timings](benchmark-method.md#repeat-copy)

### Direct Ingest sources and metadata follow-up

Orchestrator with Gemini 4 Neon Extra High reviewed `c521d3f..1d9358a` in the same conversation. The provider recorded the request at step 523 and the final response at step 582. A replacement card at the same mount path could inherit the preceding card's capture list. Ingest now clears the affected scan and plan on unmount, requires an explicit reread, and checks directory and volume identity around scans and planning and before confirmation. The signed app was exercised with two read-only images mounted at the same path. The new review listed the replacement's files. [Verification](verification.md#post-alpha-transfer-checkpoint)

The review found that an undecodable Nikon RAW may contain a readable XMP packet. A synthetic Nikon TIFF verified that the previous Batch Template could write a caption fragment into the sidecar and mask the original embedded text in Frame Details. Frame Details and Batch Template now use valid physical Nikon XMP when ImageIO cannot furnish the image metadata. Both caption append orders preserve the original text. Missing and malformed packets with no readable fallback stop the caption write. The tests verify that the RAW bytes stay intact. Nikon keyword and other IPTC inheritance and variable expansion still use a separate resolver and need comparison against frozen transfer replay.

Other items for follow-up are early destination-containment checks before scanning a whole drive, mount-list request ordering, a possible read-only bookmark issue on physical cards, and releasing retained folder access for stopped manual Copy jobs. The reviewer found no new issue in incomplete-Ingest reservations or restored-sidecar reporting.

## Neon Orchestrator

Orchestrator Gemini 4 Neon Extra High completed a complexity review in the local checkout. It reviewed the preview, grid, media cache, and metadata paths. Its two recommendations focused on the interface.

| Finding | Design change |
| --- | --- |
| Preview navigation had three dispatch paths. A path that reached the native scroll view or filmstrip could bypass the preview monitor’s checks for text fields, sheets, and controls. | Use one window-scoped preview event monitor. Keep the scroll views responsible for image presentation and click focus. |
| The grid and filmstrip rebuilt their own capture indexes and mirrored selection and review state that the tab and workspace already own. Visible loads and prefetch calculated their size buckets separately. Every recycled tile restarted the viewport rating timer. | Read the shared capture index and review state and share the thumbnail size calculation. Drive the delayed rating batch from viewport and layout changes. Preserve reload of reused tiles. |

The review advised keeping decoded cache lookup, decode scheduling, and focused metadata version checks. Those paths protect warm image presentation and prevent stale asynchronous results.

The follow-up in the same Orchestrator Gemini 4 Neon Extra High conversation recommended selecting the early natural-order prefix before sorting the rest, and testing backup resume after a completed primary XMP has been edited. The scan experiment supported the bounded prefix selection. The existing intermediate publications stayed in place so browsing can grow beyond the first screen while the scan continues. [Scan results](benchmark-method.md#early-natural-order-prefix)

The backup test confirmed that the original source is required for an edited XMP whose original bytes never reached the backup. The core fault harness and the GUI with a forcibly detached disposable disk image both preserved the edited primary sidecar and completed the missing backup from the restored source. Neon also identified a cold-start race in the reservation map. An isolated workspace harness reproduced the race and verified the fix with cold, synchronizing, loaded, and unreadable journal states. [Recovery evidence](../Build/Benchmarks/gui-soak-2026-11-24)

In a third pass, Neon reviewed the transfer footer and agreed that keeping live job snapshots in the footer removes that observation from the enclosing workspace. The signed app verified that progress, photo stepping, and Transfer History still work together. [Footer verification](verification.md#local-verification)

Neon recommended reducing the work in each progress callback. A Release microbenchmark showed that repeated destination normalization dominated the original calculation. The implemented index caches unique destination IDs per role and group and derives readiness from journal-backed receipt statuses. This uses the same completion rule as history recovery and handles aliases shared across several groups. The automated test compares every emitted snapshot with the original calculation through a failure after publication and a journal reopen. The signed app also completed the primary after virtual backup loss, saved a primary XMP edit, and resumed only missing backup files after relaunch. [Readiness benchmark](benchmark-method.md#transfer-readiness-calculation) · [Recovery receipts](../Build/Benchmarks/copy-readiness-2026-11-24/recovery)

After the native Open-click comparison, Neon recommended tracing the external mouse-up through the picker completion callback, scan kickoff, first batch delivered to the main actor, and existing first thumbnail layer marker. Measure the first 24 distinct rendered layers against the externally sampled 24 photos to separate rendering from presentation. If the callback-to-scan interval shows a material cost, its recommended candidate is to activate and retain the folder lease immediately and persist the security-scoped bookmark outside the first-render path. Verify that immediate scanning, reopening by bookmark after relaunch, and reconnecting an offline volume still work. [Open-click benchmark](benchmark-method.md#native-open-click-to-24-thumbnails)

The four resulting profiles put authorization and bookmark persistence at a 4.7 ms median. The interval from scan request through first batch delivery had a 439 ms median. The Release core benchmark on the same folders delivered batches in 12.9 and 55.6 ms, depending on folder size. Measure the worker start, first production, and main-actor receipt separately before changing the open path. [Folder-open stages](benchmark-method.md#slug-folder-open-stages)

Orchestrator Gemini 4 Neon Extra High also reviewed the tab update and the same-path JPEG regression test. It confirmed that sharing the capture array preserves the original order when a user applies and clears a sort. It recommended testing an early return for unchanged rescans by watching for needless observation notifications, with a paired-JPEG replacement as the change control. The optimized benchmark still measured about 32 ms to apply a fresh but equal 10,000-capture scan with existing marks. For the next presentation test, Neon recommended comparing continuous grid scrolling during a verified ingest with an idle run at the same scroll rate. Sample frame gaps and blank tiles separately, and correlate recurring hitches with Instruments. [Review-tab measurement](benchmark-method.md#review-tab-updates)

In a separate Orchestrator Gemini 4 Neon Extra High review, Neon confirmed that the two existing ImageIO counters are sufficient for the measured worker change. The difference between the total and grid counts measures active Preview workers because workers increment and decrement using the priority captured when they launch. That also keeps accounting balanced when a running prefetch gains a visible subscriber. The release uses one stateless admission function and a table-driven limits test. The signed app separately verified warm scroll return, Preview stepping, verified ingest, RAW detail, and RAW fallback. [Worker comparison and release evidence](benchmark-method.md#three-grid-workers-in-the-signed-release)

Orchestrator Gemini 4 Neon Extra High reviewed the filename filter’s keyboard focus. The app now requests text focus after the search field mounts and hands focus back to the active AppKit grid after Find closes. Neon also identified that a zero-match query could leave the grid without a focused photo after clearing. The added regression check verifies that focus returns when results reappear, with the previous selected photo preferred when visible. [Local verification](verification.md)

In the rename and thumbnail follow-up, Orchestrator Gemini 4 Neon Extra High found that Resume could bypass the reservation for an interrupted rename. It also found that cached images could still consume speculative task slots. The retry path now uses the same reservation check as a new job, including verified fallback paths for unfinished copies. This allowed the transfer start path to drop its separate history wait. Prefetch consults the existing decoded cache before creating a task. [Recovery and grid checks](verification.md)

Neon reviewed the destination capture-name checks. It found that an in-place rewrite could keep the original inode, that checking the item's own filename masked the exclusive rename in a regression test, and that rename preflight repeated the same companion probes. Copy recovery now checks the size and modification time along with the inode. The exact destination continues through the existing direct checks and exclusive publication. Rename preflight checks each pending stem once, then checks around each move. Near the APFS filename limit, enumeration checks real filenames whose shorter Unicode spellings can fit. [Regression tests and timing comparison](../Build/Benchmarks/capture-recovery-followup-2026-11-24)

### Live folders and interrupted renames

Orchestrator Gemini 4 Neon Extra High reviewed the per-tab scan queue, rename path translation, and filesystem watcher. The follow-up covered three concrete cases.

| Finding | Decision |
| --- | --- |
| Stop or a journal error can occur after a completed group is already on disk. Publishing the folder before reconciling that group can lose its selection and pin and leave picks and labels under the old filename. | Read the exact persisted job and move review state for fully verified groups before releasing the folder scan. Leave incomplete groups reserved for Resume. |
| An open tab can reach the renamed directory through a symlinked ancestor while its first scan is still pending. Its capture list cannot establish directory identity yet. | Match the journal path to the open folder first and use the directory descriptor's actual path for aliases. |
| A filesystem watcher can be closed while its callback is active. | Give the FSEvents stream ownership of the callback context through its retain and release hooks. [Apple FSEventStreamContext documentation](https://developer.apple.com/documentation/coreservices/fseventstreamcontext) |

Neon suggested delaying watcher follow-ups by another 300 ms. The app keeps one queued follow-up without that added delay. Native notifications already coalesce, and the measured first arrival was 1.40 seconds with the immediate follow-up. The final publication after the burst took 1.47 seconds in the updated model and 1.15 seconds in the baseline. [Live-folder benchmark and regression evidence](benchmark-method.md#live-folder-refresh)

### Targeted folder refresh and Nikon captions

Orchestrator with Gemini 4 Neon Extra High reviewed `9d964a7..3830439` in **Slug: Alpha Code Review**, including the Nikon fix in `4ef97c9`. Antigravity recorded request step 583 and final response step 650. Its source review found that a watched-root event with a trailing slash could be discarded, even when its batch also named a changed photo. Both root path spellings now request a full scan. The classifier test covers an event without flags and a directory-modified event, alone and alongside a file event. [Classifier tests](../Tests/FrameReviewCoreTests/FolderEventsTests.swift)

The reviewer flagged coarse directory timestamps and uncertain filesystem event delivery on other volumes. It also identified cases where ambiguous atomic replacements may fall back to a full scan. A standalone APFS probe observed a root-change event and later events on a replacement directory at the same path. The signed app separately displayed a newly arrived RAW/JPEG pair, refreshed a same-path JPEG thumbnail while the frame stayed selected, and displayed subsequent arrivals in the replacement directory. Those checks cover local APFS. The trailing-slash event shape is covered by the classifier test. [APFS arrival measurements](benchmark-method.md#refresh-from-file-events)

The review traced older transfer replay through its recorded metadata reader and planned digest check. It also identified two remaining Nikon cases for fixture testing. A decodable NEF with a malformed physical XMP packet may inherit an ImageIO camera caption, and mixed caption, keyword, or IPTC operations on a count-zero NEF can read different sources. The current Nikon tests verify caption prepend and append when ImageIO returns no image, refusal when no readable metadata is available, and preservation of the RAW bytes. [Nikon tests](../Tests/FrameReviewCoreTests/NEFCaptionInheritanceTests.swift)

### Preview inspection

Orchestrator Gemini 4 Neon Extra High reviewed the new pixel scale, linked AppKit panes, and decode requests. Preview now follows clip-origin changes for linked panning and suppresses feedback when placing the peer. A loading pane clears stale scroll extents while keeping its intended inspection position.

In its two-window review, Orchestrator Gemini 4 Neon Extra High found that the Contact Sheet’s locally presented Batch Template left Preview keyboard commands active. The signed app reproduced the change from candidate 3 to candidate 4 while the template was open. The template now uses the same workspace-level interaction gate as transfer sheets, dialogs, and folder pickers. Neon also flagged the cost of updating a full diffable snapshot in each visible collection when a filter or rescan changes the folder projection. Warm stepping results did not isolate that work. A filtered comparison should measure snapshot application, thumbnail decoding, and time to the next displayed photo before changing the grids. [Window checks and timing](../Build/Benchmarks/review-windows-2026-11-24)

A draft stays at Fit until the inspected rendition arrives. The app uses the stored pointer anchor to place the full image. It also rebases an active drag if the image changes size between pointer events. RAW Detail can reuse a Fit-sized JPEG during rendering. A failed RAW render can still request the larger JPEG for inspection. Zoomed reads use the same size buckets as Fit at each window size. The memory reserve remains conservative pending a measured peak-memory comparison. [Pixel checks and tests](../Build/Benchmarks/focus-inspection-2026-11-24)

### Folder review continuity

Orchestrator Gemini 4 Neon Extra High found that Quit could skip a pending pick, label, or template write when the folder session was already saved. It also found that a temporary first focus during a progressive scan could receive an edit before the saved focus arrived. Quit now drains both writes. The Contact Sheet can show thumbnails while saved focus is pending, and an explicit photo choice takes precedence. Capture-date and rating projection updates also refresh the inspector when they resolve the saved focus. [Signed app and regression checks](../Build/Benchmarks/review-sessions-2026-11-25)

### Caption and rename stability

Orchestrator Gemini 4 Neon Extra High found that source companions omitted before rename preview could otherwise leave a zero-progress job in the journal. Rename planning now checks both stems in one descriptor-pinned directory pass and rejects the incomplete plan before a job is recorded. A foreign file at an already-moved source name is identified as the file to preserve and move aside. Keep Draft also refreshes stars from the newly read sidecar. The signed app verified planning, recovery, and reloading a draft when the photo itself changed. [Native and automated checks](../Build/Benchmarks/metadata-transfer-stability-2026-11-25)

Orchestrator Gemini 4 Neon Extra High reviewed the Contact Sheet's window visibility and focus ordering. It identified a possible second layout pass on restore and noted that a filtered edit can still update a large diffable snapshot while the sheet is hidden. The signed release bounds the layout retry, and a native check restored a selection that had moved 926 frames while minimized. The proposed next comparison measures 10,000-capture Preview p95 with the Contact Sheet open behind Preview, minimized, and closed, during ordinary stepping and filtered removals. It also times restore after moving far past the old viewport. [Contact Sheet request counts and restore checks](../Build/Benchmarks/grid-visibility-2026-11-25)

## Carbon High

Gemini 4 Carbon High reviewed the implementation plan, Swift source, test suite, and benchmark method in the local checkout on November 24, 2026. The Antigravity conversation records the project critique. I summarized the findings here and checked the hot-path observations against the source.

| Finding | Decision |
| --- | --- |
| Visible cells individually read ratings and published updates to the entire rating dictionary. RAW metadata reads could compete with the first thumbnails and with saving a rating. | Batch recent viewport ratings after image requests start. Cancel work as the viewport changes, and keep background reads away from the writer. |
| Preview waited for an actor hop even when an exact full preview was in memory. Resizing a tile also cleared the displayed pixels before replacement. | Consult the same decoded cache synchronously for an exact preview or matching draft. Keep the visible thumbnail while a different-sized rendition loads. |
| Filename ordering repeatedly canonicalized and compared full paths, before opening the first batch. | Index flat folders by stem, normalize the directory once, and keep the stable natural sort. The same optimized scanner serves the benchmark and the app. |
| A trailing debounce could keep deferring refresh throughout a stream of ingest events. Prefetch could occupy both non-preview decode slots. | Throttle refresh with one pending timer and reserve capacity for visible decoding. |
| A rating waits for a verified XMP write before advancing. Rapid corrections can arrive during the pending write. | Measure key-to-feedback on real media and design coalesced edits with clear pending and failure states. Retain the verified write before reporting a portable rating saved. |
| Durable ingest may incur multiple flush barriers per file. A primary container and its companions can become visible at different points. | Profile flush costs on APFS and removable media. Test capture-group visibility and crash recovery together before changing publication or barrier ordering. |
| Cache encoding costs, small embedded RAW previews, filename-shaped sidecars, keyword edge cases, and RAW-only handoff deserve separate fixtures. | Keep verified Sony and Capture One behavior as the baseline. Add format and sidecar fixtures before expanding rewrite or handoff behavior. |
| History loads every job and item. The review also found rename-resume and preview navigation edge cases. | Test and optimize history and operation recovery as a separate pass. Keep the durable per-item receipts and group companion semantics. |

Antigravity also recommended measuring actual frame presentation, scrolling hitches, and input response during ingest. The viewport comparisons cover native picker dismissal to 15 thumbnails and Open-button mouse-up to 24 thumbnails. The hour-long GUI soak and the Slug: hitch control completed. The controlled two-app ingest repeat used four verified copies and matched all 40 preview frames in each scored run, with app order reversed for the second pair. [Benchmark procedure and results](benchmark-method.md)

## Expanded Ingest review

Orchestrator Gemini 4 Neon Extra High reviewed incremental receipt proofs, nested destination publication, and progress during large transfers. Manual preview dismissal now cancels the planning task and propagates cancellation to the worker. Verified receipts follow the approved destination path when the same folder changes primary or backup role. Existing destination subfolders use the spelling reported by the opened directory descriptor, and folder creation cleans up its owned empty directory if verification fails after publication. Backup errors during template writes are isolated by destination.

Transfers now report counts, changed receipts, and released captures. Slug: preserves every release when the main thread coalesces progress updates. It opens the first verified folder and reads the journal again after Stop. The isolated 2,000-item benchmark reduced median reporting time from 35.62 ms to 8.30 ms. The live 2,000-file test held time to first verified primary capture near 65 ms and matched every output and journal hash. [Benchmark and native verification](../Build/Benchmarks/transfer-progress-deltas-2026-11-25/README.md)

## Expanded IPTC and XMP review

Orchestrator Gemini 4 Neon Extra High reviewed the metadata paths in the **IPTC and XMP Metadata Review** conversation on November 25. It reproduced an RDF shorthand mutation that ImageIO rejected and identified how a structured row could inherit unrelated fields from a replaced row. Slug: now expands attribute shorthand into an RDF description before adding fields, preserves unchanged rows in place, and checks the identity of edited rows before carrying opaque data forward. The tests cover independent ImageIO parsing, duplicate rows, and atomic refusal when a replacement would discard an unrelated field.

Neon also found that clearing the primary creator could discard later legacy bylines, and that rating-only JPEG writes could miss competing Photoshop XMP. The writer rejects those cases before publication. The advanced inspector builds its controls when expanded, the schema lookups are cached, and viewport ratings and labels are read off the main actor in groups of up to 16. The per-capture version and write-generation checks still run before applying the results. [Local verification](verification.md) · [Catalog timings](../Build/Benchmarks/iptc-legacy-2026-11-25/catalog-workload.json)

### Native XMP template interchange

Orchestrator Gemini 4 Neon Extra High completed a read-only XMP metadata design review. Start with a small codec that reads an explicit XMP template apply mask and reports each enabled operation it cannot honor. Reuse the existing focus and file-write paths after staging the imported template locally. Store keywords as a list before interchange so one keyword containing a comma remains one item. Verify the flags for each added field in a native export and apply test. The synthetic export contains a leading `0x00` in both masks. Its functional role should be verified before accepting or rejecting it. [Native template fixture](../Build/Benchmarks/iptc-native-roundtrip-2026-11-25/README.md)

Slug: now uses the batch mask and reports unsupported active operations. Imports stay in a local draft. The editable keyword rows preserve individual items. The native export showed `0` for Prefix, and the prior application test verified `2` for Append. An export from the reference app’s single-image Info dialog confirmed that those files do not carry the batch mask. [Interchange field coverage](workflow-research/04-iptc-field-parity.md#workflow-and-verification-requirements)

Neon also found that the empty placeholder used by the Frame Details and template clears bypassed an existing check for multiple creators. Both forms of clear now refuse the write if the packet has co-creators. For URI-valued fields, a clear still writes an empty RDF resource. An interoperable clear needs an explicit sidecar omission marker and a verified embed test in an independent reader. The template UI also needs to make it clear when choosing an empty option will clear the selected files.

### Advanced template and review-path critique

Orchestrator Gemini 4 Neon Extra High reviewed the advanced interchange code, shared writer, and native fixture reports in **Slug: Code and Design Critique**. An independent run against the preceding build reproduced its preservation case. Replacing a `dc:subject` Bag containing agency qualifiers dropped them. The updated writer refuses to detach qualified keyword, creator, headline, or default-language values when doing so would discard the qualifiers. Keyword Append extends a supported Bag in place. The Batch confirmation names active marks and clears, and the collapsible sections show active-operation counts.

The review also identified blank nested list rows and location placeholders as candidates for a shared normalization rule. Review-mark loading opens the same parent directory for each capture and can read a JPEG header before opening that JPEG again with ImageIO. Changes there need a controlled benchmark with ordinary, paired, and extended-XMP images and the existing version and cancellation tests. [Keyword interoperability evidence](../Build/Benchmarks/iptc-native-roundtrip-2026-11-25/keyword-hierarchy-native-apply.json)

## Carbon code audit

Gemini 4 Carbon High completed the read-only **Slug: Code Review** on November 25, 2026. The Antigravity conversation ID is `668d93d2-060f-4373-b51d-ea75c279efec`. Carbon read the app, core, tests, and design documentation. It reported the following source findings. Runtime reproduction and fixes are tracked individually.

| Priority | Finding and verification target |
| --- | --- |
| High | Frame Details joins keywords with commas and splits them on every edit. Adding a keyword can split a literal such as `Cambridge, MA`. Use individual rows and verify adding, editing, and removing one item through Save & Next. [MetadataInspector.swift](../Sources/FrameReviewApp/Metadata/MetadataInspector.swift) |
| High | Quit can bypass an active transfer after the commit task hands off to the worker. Verify a controlled stop during a multi-group rename drains its journal and review-mark reconciliation before quitting. [FrameReviewApp.swift](../Sources/FrameReviewApp/AppShell/FrameReviewApp.swift) · [Transfers.swift](../Sources/FrameReviewApp/Transfers/Transfers.swift) |
| High | Stale bookmark refresh creates the replacement from the standardized URL, can persist a nil bookmark, and can miss or reorder a Favorite. Test failure preservation and in-place replacement independently. [FolderAccess.swift](../Sources/FrameReviewApp/Folders/FolderAccess.swift) |
| High | Review-mark loads can cache missing marks after a read failure, swallow cancellation on the final capture, and keep failed inspector state after reauthorization. Distinguish unreadable input from genuine absent marks and test retry during a lease change. [XMPStore.swift](../Sources/FrameReviewCore/XMPStore.swift) · [WorkspaceMetadata.swift](../Sources/FrameReviewApp/Metadata/WorkspaceMetadata.swift) |
| Medium | Ambiguous captures can read the same path for sidecar metadata even though their scan signatures omit XMP. Verify which marks and captions are attributable to each image when stems collide. [PhotoLibrary.swift](../Sources/FrameReviewCore/PhotoLibrary.swift) · [WorkspaceMetadata.swift](../Sources/FrameReviewApp/Metadata/WorkspaceMetadata.swift) |
| Medium | Trailing blank list lines and emptied structured entries can fail template export. Keep an intentional Clear distinct from an editor placeholder and test native round-trip. [IPTCFieldsEditor.swift](../Sources/FrameReviewApp/Metadata/IPTCFieldsEditor.swift) · [PhotoMechanicTemplate.swift](../Sources/FrameReviewMetadata/PhotoMechanicTemplate.swift) |
| Medium | Embedded label lookup may open a paired JPEG twice. A raw XMP parse error can also prevent the ImageIO fallback. Verify both a fast-path hit and fallback for nonstandard XMP before changing the read order. [XMPStore.swift](../Sources/FrameReviewCore/XMPStore.swift) |
| Medium | Modified arrow and Escape events can reach the review handler ahead of AppKit commands. Verify the expected pass-through and preserve Shift selection. [Workspace.swift](../Sources/FrameReviewApp/AppShell/Workspace.swift) |
| Lower | Recursive card scan can enumerate the root twice. Capture Date sorting constructs a DateFormatter for each photo. Compare scan timings and test EXIF offset and malformed dates before changing the parser. [PhotoLibrary.swift](../Sources/FrameReviewCore/PhotoLibrary.swift) |
| Lower | Self-authored sidecars can cause a watcher-driven metadata reread. Establish that the cached revision belongs to the verified write before suppressing rereads. Carbon also identified three Combine subscriptions that can use the same NotificationCenter approach as the native views. [Workspace.swift](../Sources/FrameReviewApp/AppShell/Workspace.swift) · [WorkspaceMetadata.swift](../Sources/FrameReviewApp/Metadata/WorkspaceMetadata.swift) |

Carbon found two adjacent Caption Writer branches with identical outcomes. It identified three declarations with no in-project callers: `cachedThumbnail(for:)`, `openAutoIngestRule(_:mountedAt:)`, and `AutoIngestMount.pathKey`. The latter two were removed after checking callers. The destination snapshot reporter still has test callers. Its assertions need to migrate before removing that reporting mode. Carbon also found repeated eligibility and normalization predicates. The descriptor-based filesystem checks still need to run on their open descriptors, and the UI and writer may apply different rules to empty fields because the writer must preserve unknown metadata.

The current candidate replaces the Frame Details comma-splitting editor with individual keyword rows, keeps blank Add placeholders local until they contain a value, and updates stale bookmark persistence. The direct review-mark sidecar path was benchmarked with the digest retained. [Verification](verification.md) · [Review-mark benchmark](benchmark-method.md#sidecar-reads-during-review)

The next candidate implements the Quit confirmation and drains the accepted transfer before checkpointing. Review-mark reads now retain successful neighbors, retry unavailable files after reauthorization, and reject results from the old lease. Template export normalizes blank list entries while preserving the draft and deliberate clears. The partial rename, commit handoff, Auto Ingest, folder recovery, and XMP cases passed both builds’ automated suites. [Verification](verification.md)

The following build resolves metadata attribution for split captures, hands system navigation chords back to AppKit, and removes the duplicate Caption Writer fallback. It also reuses capture-date formatters and groups recursive scan entries in the directory walk. The benchmark separated those two optimizations from their baselines. [Verification](verification.md) · [Capture dates and card scanning](benchmark-method.md#capture-date-sorting-and-card-scanning)

## Capture Time and Sony review

Gemini 4 Carbon High completed the read-only code review and analysis, conversation `fdf8baa0-414d-444f-b6bd-a754b7db7a59`. The review covered physical EXIF, TIFF and JPEG bounds, reopened transfers, Sony ARW publication, embedded previews, and unused code. [Current verification](verification.md)

| Finding | Follow-up |
| --- | --- |
| Capture Time could generate an empty XMP sidecar when a copy or ingest source had neither a physical clock nor existing XMP. | Reproduced on both transfer routes. The builder now omits an empty generated sidecar and records the absent path in the journal. Tests cover a sidecar appearing after review, after reopen, and before publication, plus retry and byte-for-byte preservation of existing XMP. [Transfer tests](../Tests/FrameReviewCoreTests/PhotoCopyMetadataTests.swift) |
| Copy recovery could replace a valid folder bookmark with an empty one when it reconstructed the exact destination as a child lease. | Verified that a plain URL can fail to mint a security-scoped bookmark. Copy recovery reuses the exact authorized lease, saves existing bookmark data when a new grant is unavailable, and shows **Reconnect** for a missing destination. [Folder access tests](../Tests/FrameReviewAppTests/FolderAccessTests.swift) · [Copy recovery tests](../Tests/FrameReviewAppTests/CopyPhotosTests.swift) |
| The EXIF reader treated repeated optional tags as absent and dropped padded subseconds. | Reproduced with little- and big-endian TIFFs. The reader now rejects conflicting original clocks and repeated optional clock tags, preserves valid padded precision, and checks descriptor stability across reads. Public Nikon and Sony fixtures still retain their recorded clocks. [EXIF tests](../Tests/FrameReviewCoreTests/PhotoLibraryTests.swift) |
| Embedded writes reread complete camera files and may clear the displayed preview while a matching new revision decodes. | The saved-sidecar command removes one full image read and packet parse per changed file. Switching tabs lets the batch continue. Closing the source tab cancels pending writes and reports the files already updated. A native folder event during the swap preserved the affected JPEG's cached thumbnail and Fit pixels while a new sibling appeared. An outside replacement decoded normally while the writer was paused and retained its bytes after the conflict. [Verification](verification.md) · [Embed path](../Sources/FrameReviewApp/Metadata/WorkspaceEmbeddedMetadata.swift) |
| JPEG EXIF lookup shares the general metadata header walk. Sony’s ARW allowlist also has additional tag families to check. | Check incremental header traversal, legal JPEG coding modes, and short reads. Before changing ARW eligibility, verify camera-authored Artist and Copyright tags and review SR2 offsets on genuine files. [JPEG reader](../Sources/FrameReviewCore/JPEGXMP.swift) · [Sony reader](../Sources/FrameReviewCore/SonyARWXMP.swift) |

## HEIF and Canon CR3 review

Gemini 4 Carbon High completed the read-only follow-up in conversation `fa2ab330-20ba-4b16-9026-7fcc86163adf`. Its findings cover editorial dates, capture sorting, primary-image metadata, file creation date fallback, journal compatibility, and repeated metadata reads. [Verified candidate](verification.md#local-verification)

| Finding | Evidence and follow-up |
| --- | --- |
| Frame Details can display a synthesized editorial Date Created on JPEG, TIFF-based formats, or AVIF. Capture Date sorting can also discard fractional seconds and follows ImageIO’s first image. | Frame Details now reads stored editorial dates in supported JPEG, classic TIFF, and AVIF layouts. Capture Date sorting uses physical EXIF with fractions when the format provides it, and uses the primary image for native fallback. The reproduced JPEG pair sorts in capture order, and TIFF and AVIF transfers retain their accepted sidecars. [Original reproduction](../Build/Benchmarks/iptc-native-roundtrip-2026-11-25/primary-heif-review/carbon-date-reproduction.json) · [Current verification](verification.md#local-verification) |
| Fallback ImageIO metadata can obscure container provenance. | Reproduced ImageIO accepting one of two conflicting primary packets in HEIC, AVIF, and a modified iPhone 15 Pro original. The reader now withholds those packets and keeps the preceding sidecar and subsequent paired JPEG label rules. The auxiliary-only samples returned empty in both readers. A readable CR3 with no ImageIO metadata now supplies its stored caption, marks, and IPTC fields. Genuine Canon CMT1 tags supply the creator and copyright when those fields are absent from XMP. Previous Copy and Ingest journals reproduced their original sidecar bytes. [CR3 readback](../Build/Benchmarks/iptc-native-roundtrip-2026-11-25/container-editorial/cr3-readback.json) · [Transfer replay](../Build/Benchmarks/iptc-native-roundtrip-2026-11-25/container-editorial/cr3-transfer-replay.json) |
| TIFF XMP padding and unavailable file creation time can select the wrong fallback date. | The current reader recognizes UTF-8 XMP padded with NULs in classic TIFF and preserves the original clock in already accepted recipes. File-system coverage for unavailable creation time remains open. [TIFF verification](verification.md#local-verification) |
| Repeated HEIF table reads, duplicate box helpers, and redundant opens add I/O and complexity. | The reader loads each bounded item information and reference table in one read, retaining the 1 MiB limit per table and the packet extraction checks. All 24 comparisons returned identical EXIF and XMP packets or identical absence. On the iPhone 15 Pro fixture, a warm XMP lookup took 110 µs versus 214 µs, with 21 file reads versus 193. [Bounded read benchmark](../Build/Benchmarks/iptc-native-roundtrip-2026-11-25/container-editorial/bounded-table-reads.json) · [Primary HEIF journal replay](../Build/Benchmarks/iptc-native-roundtrip-2026-11-25/primary-heif-review/cross-version-transfer.json) |
| New journals still write the older reader flag and schema coverage can expand. | Keep compatibility for accepted transfers. The current candidate resumed genuinely interrupted revision-3 Copy and Ingest journals with exact XMP. Add a separate case for the older flag-only HEIF and CR3 schema before simplifying journal encoding. [Journal evidence](../Build/Benchmarks/iptc-native-roundtrip-2026-11-25/primary-heif-review/cross-version-transfer.json) |

## RAW preview reuse and saved metadata review

The read-only code review, conversation `2e639af9-80ae-4194-a84f-ca1a0232f375`, asked Gemini 4 Carbon High to check verified publication, outside replacements, RAW preview reuse, and exact fractional XMP ratings. Antigravity ended the run at its individual quota limit on November 25, 2026 and reported a renewal time of 8:29 p.m. Eastern. [Local verification](verification.md)

## Nikon NEF embedding review

The read-only **Nikon NEF XMP Code Review**, conversation `a534ff74-610b-44d6-b47d-4db33484094b`, asked Gemini 4 Carbon High to review TIFF slot aliases, fixed-size replacement, layout refusal, and XMP byline precedence. Antigravity accepted the request and was still analyzing when the signed Nikon candidate completed verification. A separate local audit reproduced and fixed a NikonNEFInfo lens-data alias during that run. [Candidate verification](verification.md) · [Alias reproduction](../Build/Benchmarks/nikon-nef-2026-11-25/alias-refusal.json)

## Export V1 design checkpoint

Antigravity's **Orchestrator Gemini 4 Neon Extra High** completed a read-only review of `242212e` in **Slug: Alpha Code Review**, conversation `b44e4e2d-7580-4c58-8c21-57c7b1e309ce`. Antigravity recorded request step 651 and final response step 686. The review recommended freezing the visible selection and rechecking each RAW, JPEG, and sidecar before handing verified copies to an independent exporter. The manifest would use opaque capture IDs and relative paths. Keep accepted receipts out of retries and leave missing or uncertain results pending. Neon recommended prototyping `NSUserUnixTask` for user-installed exporters that return receipts and keeping `NSWorkspace` document handoff for interactive apps. [Export extension design](implementation-plan.md#export-extension-design)

A separate local probe on macOS 27.2 used ad-hoc signed disposable bundles and synthetic JSON. `NSUserUnixTask` ran the script from the sandboxed host's Application Scripts folder and rejected the same script in `/private/tmp`. The script read the staged request and delivered the complete receipt by the callback. An exit with status 11 returned an error. A cooperating script honored a job-local stop marker and wrote an explicit cancellation receipt.

In the same probe, `NSWorkspace` acknowledged launch before the result was ready. The sandboxed receiver could access the opened request. macOS denied writes to its unopened sibling result. Opening a precreated result as a second document gave the receiver access to write the receipt. A fixture receiver stayed running after both termination requests returned `false`. These observations cover the disposable runner prototype. the app's Export workflow remains a separate implementation step. [Probe source and receipts](../Build/Benchmarks/export-runner-prototype/README.md)

## Production Export review

Antigravity's **Orchestrator Gemini 4 Neon Extra High** completed a read-only review of the Export working tree against `280329c` in **Slug: Alpha Code Review**, conversation `b44e4e2d-7580-4c58-8c21-57c7b1e309ce`. The request was step 687 and the final response was step 714. The reviewed areas included the protocol, staging, job store, app workflow, native launcher, and reference folder exporter. Stage ownership now carries through job registration. The launcher revalidates the stage before handing control to the helper, and Slug: records a failure before launch separately from an attempted export. [Export workflow](../Sources/FrameReviewApp/Transfers/ExportWorkflow.swift) · [Helper launcher](../Sources/FrameReviewApp/Transfers/ExportPluginRunner.swift)

Neon recommended cleaning up owned staged copies when job registration fails, leaving accepted receipts intact when the reference helper repeats a partial job, and keeping the original runner error when a partial receipt is checked again. It also recommended showing pending captures individually when a receipt omits them, ordering recent jobs by their stored creation time, isolating individual exporter installation problems, and checking window close and reentry during preparation. Preserve a job awaiting a late receipt after app relaunch unless the helper's return is known. These are source review recommendations. [Job store](../Sources/FrameReviewApp/Transfers/ExportJobStore.swift) · [Reference folder exporter](../Examples/ExportExtensions/LocalFolder/export.py) · [Protocol guide](export-extensions.md)

## Transfer History review

Antigravity's **Orchestrator Gemini 4 Neon Extra High** completed a read-only review of the Transfer History working tree against `a843515` in **Slug: Alpha Code Review**, conversation `b44e4e2d-7580-4c58-8c21-57c7b1e309ce`. The request was step 715 and the final response was step 748. Neon found the projection migration and status triggers consistent with older writers, and confirmed in source that the local review key handler excludes the History window.

- **Backup recovery.** Neon traced a source-sidecar absence check that can prevent recovery from a verified primary. A local two-volume APFS probe reproduced it with a Capture Time template that generated no sidecar. A late XMP blocked the backup both before its stage was verified and when a verified stage awaited publication. The unchanged-source control completed. In the reported untemplated case, the optional absence check runs at preview and confirmation but the reviewed planner does not persist it in the items, so that local backup completed. The existing single-destination test explicitly requires late XMP refusal after reopen and at publication. It exercises no verified sibling. Preserve that guard for original-source publication. If permitting recovery from an already verified sibling, confirm the approved capture group and matching digest before using it. Retain destination identity and companion checks. Treat an older stage as eligible only with independent matching sibling proof. [Copy worker](../Sources/FrameReviewCore/FileOperations.swift#L1250) · [Late-sidecar test](../Tests/FrameReviewCoreTests/PhotoCopyMetadataTests.swift#L503)
- **Reconnect.** Reconnect must cover the actual unfinished source and destination folders, including a verified primary that can supply a backup. The reviewer found that summary paths can point to a different subfolder and that pending items can miss actions available on failed items. It also found that raw bookmark path comparison can reject a canonical alias and that resolving an existing grant again can retain duplicate leases. Use one shared set of relevant recovery folders, verify the reconnected grant, and reuse retained scopes. [History detail](../Sources/FrameReviewApp/TransferHistoryView.swift) · [Folder access](../Sources/FrameReviewApp/Folders/FolderAccess.swift)
- **Focus and detail loading.** Make the native key-window change observable to command validation and keep competing commands and Auto Ingest out of the History reconnect picker. Retry a selected detail after a transient read failure. The reviewer raised contention and cancellation risks under SQLite's rollback journal. Measure read and writer latency under a populated journal and an active write before changing the journal mode. [History lifecycle](../Sources/FrameReviewApp/TransferHistory.swift) · [Journal reader](../Sources/FrameReviewCore/FileOperations.swift#L2702)

## Folders, Find, Rename, and Settings review

Antigravity's **Orchestrator Gemini 4 Neon Extra High** completed a read-only Stage 4 review against `ab690c6` in **Slug: Alpha Code Review**, conversation `b44e4e2d-7580-4c58-8c21-57c7b1e309ce`. The request was step 749 and the final response was step 851. Neon found the lightweight Rename setup, Contact Sheet and Preview filter summaries, and frozen Auto Ingest presentation consistent with the approved workflows.

- **Rename.** The reviewed preview could accept a replacement at a captured filename. A stale commit could then create a failed journal whose reservation blocked a fresh Rename even when no file moved. Bind preview to the captured file revision when reading the plan, check cancellation during planning, and validate the reviewed companions before persisting. Keep the existing publication checks and preserve reservations for genuinely interrupted companion moves. Verify the zero-move rejection with a late XMP, and check case-sensitive or hidden companions. [Rename flow](../Sources/FrameReviewApp/Transfers/Transfers.swift) · [Rename workflow tests](../Tests/FrameReviewAppTests/RenameWorkflowTests.swift)
- **Folders.** A bookmark could resolve to a moved or trashed folder and lose the matching review session. Compare paths consistently to prevent trailing-slash aliases opening duplicate tabs. Neon also flagged failed rows that stayed selected, automatic folder scans during arrow navigation, and VoiceOver labels that omitted the disambiguating parent. The row label now includes the parent when needed. Verify reconnect and keyboard activation with the signed app. [Folder access](../Sources/FrameReviewApp/Folders/FolderAccess.swift) · [Sidebar](../Sources/FrameReviewApp/Folders/FolderSidebarView.swift)
- **Find and sort.** Clear Filters could leave the Find field focused, and switching away from Capture Time could leave EXIF reads running. Trim any saved whitespace-only query before restoring Find, and verify that clearing filters restores review shortcuts while preserving the selected and pinned captures. [Review workspace](../Sources/FrameReviewApp/AppShell/Workspace.swift)
- **Settings.** Slug: validates the selected editor as an application bundle with an executable before saving or using it. Auto Ingest now displays naming patterns with the same whitespace rules as planning. Open in Editor still verifies the focused original and passes its URL to the editor without writing or applying Slug: metadata. The review raised a possible race if an editor later writes while Slug: is active. A blanket metadata or transfer gate needs a demonstrated conflict on this direct-open path. Neon also identified repeated name and bundle lookups as profiling candidates. [External editor](../Sources/FrameReviewApp/Transfers/ExternalEditor.swift) · [Auto Ingest settings](../Sources/FrameReviewApp/AutoIngestSettings.swift)

## Progressive ratings and labels review

Antigravity's **Orchestrator Gemini 4 Neon Extra High** completed a read-only Stage 5 review of the progressive mark changes against `334cd4a` in **Slug: Alpha Code Review**, conversation `b44e4e2d-7580-4c58-8c21-57c7b1e309ce`. Antigravity recorded request step 852 and final response step 886. Neon checked source for folder-lease lifetime, reauthorization and cancellation, filtered focus, and the explicit empty XMP label that overrides a legacy local label.

- A captured result can become invalid during a pending write or after its write generation changes. The app now retries the unresolved mark after the pending write releases or after the current pass detects the generation change. This also covers failed writes that leave no folder event. [Mark reader](../Sources/FrameReviewApp/Metadata/WorkspaceMetadata.swift) · [Regression tests](../Tests/FrameReviewAppTests/ReviewMarkPublicationTests.swift)
- A user who changes filters or starts Find after the first partial results can interrupt saved-focus restoration. The app now chooses an eligible focus in the new list. The rejected XMP rating of −1 remains readable and only triggers a projection when a rating filter or rating sort uses it. A separate local regression test covers saved focus in a second tab when the two tabs share a mark cache. [Review workspace](../Sources/FrameReviewApp/AppShell/Workspace.swift) · [Regression tests](../Tests/FrameReviewAppTests/ReviewMarkPublicationTests.swift)
- Neon flagged sparse read batches, redundant signature work, follow-up sweeps on filter-only changes, and the first matching batch waiting behind the coalescing interval if an early batch had no matches. It identified long projection costs on slower media and a sidecar appearing and disappearing between published scans as hypotheses for controlled measurement. The local generated-JPEG/XMP probe measures model publication. It leaves native paint time and hardware contention to the signed-app benchmark. [Model reproduction](../Build/Benchmarks/stage5-mark-publication-2026-11-26/README.md)

## Native trackpad review

Antigravity’s **Orchestrator Gemini 4 Neon Extra High** reviewed `cc84a53..28294f0` in **Slug: Alpha Code Review**, turn 15 of conversation `b44e4e2d-7580-4c58-8c21-57c7b1e309ce`. The review covered the gesture implementation before the initial AppKit routing tests landed.

- **Preview and Compare.** The original pinch used an estimated range before it knew the photo’s dimensions. This could change the apparent zoom scale when the header arrived and send a pinch in the wrong direction on a small image. The updated viewer keeps the current image visible and applies the accumulated gesture against measured dimensions. Pinch starts from the visible scale, including when a previous 100% request is still showing a Fit rendition. Older view updates cannot overwrite a newer unacknowledged pinch. [Preview regressions](../Tests/FrameReviewAppTests/NativePreviewTests.swift)
- **Contact Sheet and interaction guards.** Contact Sheet uses one AppKit magnification responder. A blocked gesture clears its pending resize and requires a new gesture. Preview also checks the review window, dialog state, and quit state before accepting a pinch. Tests exercise both direct image and gutter anchoring in a scrolled grid. [Contact Sheet regressions](../Tests/FrameReviewAppTests/ReviewWindowTests.swift)

## JPEG metadata precedence review

Antigravity’s **Orchestrator Gemini 4 Neon Extra High** completed turn 16 in **Slug: Alpha Code Review**, conversation `b44e4e2d-7580-4c58-8c21-57c7b1e309ce`. It reviewed the committed range `a18a5d4..aaa892a`. The review traced the historical reader version through Copy and Ingest replay and found that the earlier branches and JPEG publication checks retained their prior behavior in this range.

- A stored Caption, Copyright, or Title with an empty language alternative or only a non-default language may fall through to stale legacy IPTC. This can feed the old caption into template Append.
- Physical IIM can surface trailing NUL or illegal XML characters, empty list members and invalid integers that should be resolved before metadata is inherited or written.
- Repeated matching UTF-8 declarations and mixed decodable and undecodable IIM fields need separate tests. The reviewer found cases where ImageIO could return a partial list after physical parsing declined the field.
- A malformed optional XMP value should not let ImageIO synthesize unrelated metadata or let an unsupported stored property revive older IIM. The reviewer recommended tracking property presence independently of its decoded value and applying the same precedence across mapped fields.

Independent Release probes reproduced the first two cases. The current reader returned stale legacy captions, titles, and rights for French-only or empty language alternatives. Its Copy preview also failed when appending to a legacy caption with a trailing NUL. The preceding reader successfully appended to the NUL-terminated caption. The reproduction also found that duplicate matching UTF-8 declarations can hide extended text and that ImageIO can return an incomplete list after a malformed extended keyword. Empty supplemental categories were removed during Append in both tested versions. Preserve the exact behavior of reader versions 1 through 8 for accepted jobs when correcting the new path. [Language alternatives](../Build/Benchmarks/iptc-byline-neon-2026-11-26/language-alternatives/debug-by-version.jsonl) · [Legacy text](../Build/Benchmarks/iptc-byline-neon-2026-11-26/legacy-text/versions.jsonl)

Reader version 9 implements field ownership for a parseable JPEG XMP packet and validated physical IIM. It preserves older replay, rejects inheritance from malformed values, and keeps review marks on the header-only path. A second local review found and verified a combined Caption and Keyword Append case and empty legacy author and title slots. Both cases now pass. [Verification](verification.md) · [Regression fixtures](../Tests/FrameReviewCoreTests/JPEGXMPStoreTests.swift)

The sidecar follow-up reproduced stale captions in Frame Details and stale caption inheritance on CR3 transfers. The new read path shares field precedence with batch previews. Reader version 10 extends the rule to new Copy and Ingest plans across source formats. An independent local review reproduced a write warning that persisted after an outside repair on a frame out of focus. The warning now applies only to the sidecar revision that produced it. [Inspector and transfer verification](verification.md)

Orchestrator Gemini 4 Neon Extra High completed the read-only follow-up in the same conversation, turn 17, request step 969 and final step 1071. It confirmed the replay gates and shared precedence in source. The command follow-up checks that rating and label shortcuts report a known write problem before starting a save. Keep Draft preserves the previous baseline until a readable sidecar is available. The inspector warning tracks the sidecar independently of the companion images and of the saved draft. The review also raised incomplete reporting when Embed projects an unreadable editorial field, and repeated reads in the optional Core batch preview. The shipping batch editor applies directly. Fast marks use embedded fallback when the whole sidecar is invalid XML, as covered by the compatibility tests. [Neon report](../Build/Benchmarks/iptc-sidecar-ownership-2026-11-26/neon-turn-17-review.txt)

The embedding follow-up reproduced partial output from a malformed Title, duplicate City, qualified source values, and opaque members of modeled structures. Embed now identifies these fields before publication. It merges supported top-level language alternatives, checks that the serialized packet has the intended languages, and handles explicit empty creator sequences under the existing JPEG title safeguards. The native batch completed three eligible JPEGs and named the field on each of the three refused files. Antigravity accepted a read-only review of the embedding patch in turn 18, request step 1072. [Native result](../Build/Benchmarks/iptc-embed-projection-2026-11-26/signed-native-result.png) · [Verification](verification.md)

### Structured metadata during embedding

Orchestrator Gemini 4 Neon Extra High completed the read-only review in turn 18, request step 1072 and response step 1116. It checked the publication guards, legacy IPTC clears, byline handling, and historical replay. A Release reproduction confirmed that Foundation includes XML comments in some structured field values. It also reproduced the omission of empty rows and list entries, and acceptance of an invalid RDF wrapper in Creator Contact Info. Embed Saved Metadata now identifies these fields before publication and leaves the photo and sidecar intact. An explicitly empty structured list can still clear an existing list. The report also records target language equivalence cases for separate verification. [Neon report](../Build/Benchmarks/iptc-embed-projection-2026-11-26/neon-turn-18-review.txt) · [JPEG embedding regressions](../Tests/FrameReviewCoreTests/JPEGXMPStoreTests.swift)

## Export retry review

Orchestrator Gemini 4 Neon Extra High completed a read-only review of `7f5a16d..d27aed1` in conversation `b44e4e2d-7580-4c58-8c21-57c7b1e309ce`. Turn 19 started at step 1117 and finished at step 1147. The signed native test proved retry after the original helper had returned and Slug: relaunched. It used the same job and manifest and verified that the accepted photo and its receipt entry stayed unchanged. [Neon report](../Build/Benchmarks/export-retry-2026-11-26/neon-turn-19-review.md) · [Signed retry verification](verification.md#export-extensions)

Neon identified a missing runner-return record if Slug: quits or crashes while the helper is still active. A later receipt can report completed deliveries, but retry eligibility and staging cleanup depend on confirmed runner return. A released advisory lock cannot establish that an arbitrary helper has finished. A disposable APFS image reproduced the remount condition. The same path, volume UUID, inode, and recorded creation second came back with a different device number after another image occupied the previous device slot. The signed retry test used a temporary folder on the internal volume. The current store disables retry while it is running and serializes record updates. The review did not reproduce overlapping runs or loss of an accepted result from Check Result. [Result store](../Sources/FrameReviewApp/Transfers/ExportJobStore.swift) · [Retry destination](../Sources/FrameReviewApp/Transfers/ExportWorkflow.swift) · [APFS remount readback](../Build/Benchmarks/export-retry-2026-11-26/apfs-remount.json)

Two focused regressions reproduced the hidden retry error and the package member omission. An unchanged partial receipt now keeps a retry’s runner error visible through relaunch and Check Result. A fully accepted receipt clears it. Package verification skips regular Finder `.DS_Store` files. It checks directories using that name and refuses retry when it identifies a symbolic link. [Workflow tests](../Tests/FrameReviewAppTests/ExportWorkflowTests.swift) · [Runner tests](../Tests/FrameReviewAppTests/ExportPluginRunnerTests.swift)

Retry accepts remount renumbering when the bookmark resolves to the same canonical path, volume UUID, inode, and birth time. A filesystem that supplies no volume UUID still requires the exact saved snapshot. The app takes a fresh snapshot when reopening the destination and checks it again during launch preflight. The regression covers renumbering and rejection of moved, replaced, or unidentified destinations. [Destination tests](../Tests/FrameReviewAppTests/ExportRetryDestinationTests.swift)

## Export during normal Quit

Orchestrator Gemini 4 Neon Extra High completed turn 20 of the same read-only review against `a3c543c..651b91a`. Request 1148 reached final step 1219. The signed comparison reproduced lost retry eligibility in the baseline and verified that the updated app could retry after a cooperative exporter returned during Quit. Automated tests cover both a returning helper and one that stays active after the grace period. [Neon report](../Build/Benchmarks/export-quit-2026-11-26/neon-turn-20-review.md) · [Signed verification](verification.md#export-extensions)

The review identified boundary cases around receipt persistence, an in-flight Stop request, and a helper that has not been dispatched yet. A return near the grace deadline can still leave local receipt reconciliation unfinished. A write error can also discard the in-memory return state when the app quits. These cases need controlled reproduction and a follow-up that preserves the observed result while keeping Quit bounded for a helper that stays active. Neon found no source regression in the existing transfer confirmation or metadata flush. [Export workflow](../Sources/FrameReviewApp/Transfers/ExportWorkflow.swift) · [Quit tests](../Tests/FrameReviewAppTests/ExportQuitTests.swift)

The workflow decision after this review is to warn on Quit during an active export and start a new export after an interruption. The current app requests Stop without waiting for helper return after the user confirms. [Current native verification](verification.md#export-extensions)

## Exact review filters

Orchestrator Gemini 4 Neon Extra High completed a read-only review of `485a2f2..4d05071` in conversation `b44e4e2d-7580-4c58-8c21-57c7b1e309ce`, turn 22. It confirmed exact bucket matching and session migration in source. It identified follow-up cases for Command-click dispatch, overlapping-tab mark publication, sidecar version checks, repeated visibility calculations, mark cache lifetime, and following the focused photo after a verified label edit. The report distinguishes source observations from behavior that still needs native or performance tests. [Neon findings and suggested checks](../Build/Benchmarks/exact-review-filters-2026-11-26/neon-turn-22-review.md)

## Frozen Copy Photos and Export setup

Orchestrator Gemini 4 Neon Extra High completed read-only turn 23 in conversation `b44e4e2d-7580-4c58-8c21-57c7b1e309ce`. The review used `c7704ef..d9211c5` and confirmed that setup kept its source lease and selected captures when review changed. It raised missing sidecar absence checks during publication, review command ownership, exporter validation and failure display, concurrent metadata editing, and Copy reservation admission. [Ranked findings and source references](../Build/Benchmarks/copy-export-setup-2026-11-26/neon-turn-23-review.md)

Ordinary Copy Photos jobs now carry the planned absence of a sidecar into their persisted file actions. The publication tests insert a sidecar on the last step before publishing a JPEG or a RAW+JPEG pair. Find and the Review commands are scoped to the two review windows, while Show Contact Sheet remains available to leave setup. Export rechecks the installed exporter before staging and records an exporter refused after durable acceptance as **Needs attention**.

Copy checks the frozen batch for newly edited or pending metadata and checks transfer reservations again before creating the destination or recording a job. Export checks the same batch immediately before registration and removes its staged files if admission fails. The race tests change metadata and reservations during preparation and verify that rejection leaves setup open without an accepted job. Photos outside the batch remain editable. [Copy Photos regressions](../Tests/FrameReviewAppTests/CopyPhotosTests.swift) · [Export regressions](../Tests/FrameReviewAppTests/ExportWorkflowTests.swift)

## Concurrent jobs, Auto Ingest, and export receipts

Orchestrator Gemini 4 Neon Extra High completed read-only turn 24 against `6e3211c..118871a` in conversation `b44e4e2d-7580-4c58-8c21-57c7b1e309ce`. Antigravity persisted the request at step 1433 and the final response at step 1528. Twenty generations identify the same model. Neon reviewed job status during overlap, cooperative Export Stop and receipt checks, Auto Ingest admission and remounts, and the SQLite History reader. The report distinguishes six source findings from hypotheses that need runtime or fault tests. [Ranked review and regressions](../Build/Benchmarks/job-footer-metadata-auto-ingest-2026-11-26/neon-turn-24-review.md) · [Provider evidence](../Build/Benchmarks/job-footer-metadata-auto-ingest-2026-11-26/neon-turn-24-evidence.json)

The fault tests reproduced two stale-history remount failures and a registered Auto Ingest job that could fail to start after a competing history read. Auto Ingest now waits for the refreshed history and preserves its checked reservations across registration. The Export tests verify that a partial receipt after cooperative Stop stays Stopped after repeated checks and reopening the records. Receipt and Stop errors stay with their own job. Accepting a later result updates the same footer entry, and canceling preparation leaves no unregistered receipt action. A canceled expiry cannot remove a newer outcome for the same job. Legacy window cleanup and the remaining performance hypotheses stay in the plan. [Auto Ingest tests](../Tests/FrameReviewAppTests/AutoIngestWorkflowTests.swift) · [Export tests](../Tests/FrameReviewAppTests/ExportWorkflowTests.swift)

## Custom sort correctness and native timing

Orchestrator Gemini 4 Neon Extra High completed read-only turn 25 on `17a9022..5b66a31` in conversation `b44e4e2d-7580-4c58-8c21-57c7b1e309ce`. Antigravity persisted the response at step 1594. The review found that inactive tabs could restore an obsolete order after a preset edit and that changing only the preset name could restart metadata work. The regressions reproduced both issues. The fix keeps the requested ordering separate from the active worker and reuses work for unchanged criteria. All 754 configured tests and Release signature verification passed. [Review and evidence](../Build/Benchmarks/native-contact-sheet-2026-11-26/neon-turn-25-review.md) · [Regression tests](../Tests/FrameReviewAppTests/CustomSortWorkflowTests.swift)

The first profiling pass separated native menu dispatch from the cached visible order, AppKit grid apply, geometry, and pixel output. Most of the measured warm sort delay occurred before the action reached the app. The next comparison should use the same sort action from a focused window without an open menu and an independently warmed destination viewport. [Native timing](benchmark-method.md#timing-the-menu-sort-and-grid-separately)

Orchestrator Gemini 4 Neon Extra High completed read-only turn 26 on `0040878..ac83d26` in the same conversation. Antigravity recorded the request at step 1595 and the response at step 1649. The review found that a valid warm File Size order could survive a preset edit while the visible grid still showed Filename, that a pending write could leave an incorrectly certified cache, and that the active request and the cached order treated locale changes differently. [Review and proposed regressions](../Build/Benchmarks/native-sort-dispatch-2026-11-26/neon-turn-26-review.md) · [Provider evidence](../Build/Benchmarks/native-sort-dispatch-2026-11-26/neon-turn-26-evidence.json)

The failing tests reproduced the inactive preset reversion and both pending-write cases. A cache hit now projects through the appropriate caller and records the same locale-aware request as a completed worker. A relevant write before or during resolution prevents the result from certifying the cache. The regressions cover keeping focus and selection, stale and canceled workers, a mismatched locale on an already-settled request, and the warm sort without a worker. All 758 configured tests passed and the Release build passed signature verification. [Failing tests](../Build/Benchmarks/native-sort-top-level-2026-11-26/Evidence/cache-red.log) · [Full suite](../Build/Benchmarks/native-sort-top-level-2026-11-26/Evidence/cache-fixture-tests.log)

The native comparison tested Neon's top-level menu proposal. AppKit reached the shared handler within 0.24 ms of its will-send notification. David chose the native Sort menu for the app. Continue verifying the sort choices, shared review order, and Reverse Order against the release plan. [Menu tracking results](benchmark-method.md#appkit-tracking-with-file-size-at-the-top-level) · [Sort requirements](implementation-plan.md#contact-sheet-sorting-and-arrangements)

## Capture One color portability

Antigravity completed read-only turn 27 on `2887b8b..3e7925a` with Orchestrator Gemini 4 Neon Extra High. The persisted response is step 1716. The review traced how older color data can become eligible again if Capture One removes the explicit blank from a sidecar. It also identified different NEF read paths for the grid and Frame Details and the same accessibility value for a blank label and the literal `None`. The receiving-app experiment established that Full Sync removed the blank. It did not exercise a conflicting older color after that rewrite. [Ranked findings](../Build/Benchmarks/capture-one-color-clear-2026-11-26/neon-turn-27-review.md) · [Provider evidence](../Build/Benchmarks/capture-one-color-clear-2026-11-26/neon-turn-27-evidence.json)

## Unified Log

Orchestrator Gemini 4 Neon Extra High accepted read-only turn 28 on `3e7925a..7c33e2c`. The request is step 1717 in the same conversation. The review covers durable job discovery, action scope, transfer reconnect, export receipts and the retired windows. The signed native workflows and configured test results are recorded separately. [Review request](../Build/Benchmarks/unified-job-log-2026-11-26/neon-turn-28-request.json) · [Native verification](verification.md#unified-job-details)

Neon completed turn 28 at step 1766. The regressions reproduced an older actionable export disappearing after Log rotation, Check Result admitting a simultaneous retry, and a canceled retry repeating prior per-photo failures. The fixes preserve actionable records, serialize export receipt and delivery actions, and keep pre-launch cancellation out of the previous attempt's outcome. Changing Log scope cancels the former job's reconnect sheet. The footer offers View Log when export preparation has created a record. In a signed native check, the File menu disabled Open Folder and Ingest with the Log’s Reconnect sheet active. Pressing Command-O accepted the panel's current disposable folder, as shown by the Log's “Folder access updated” banner. Both review JPEG hashes and the two journal item states matched their starting values. Switching keyboard focus to the Contact Sheet with the sheet still attached remains unverified. [Reconnect picker](../Build/Benchmarks/log-focus-4857dd1-2026-11-26/reconnect-picker.png) · [Native observations](../Build/Benchmarks/log-focus-4857dd1-2026-11-26/native-observations.json) [Neon review](../Build/Benchmarks/unified-job-log-2026-11-26/neon-turn-28-review.md) · [Failing baseline tests](../Build/Benchmarks/unified-job-log-2026-11-26/regressions-with-compaction.log) · [Passing export suite](../Build/Benchmarks/unified-job-log-2026-11-26/candidate-full-serial.log)

A real SQLite rejection reproduced recovery actions for a transfer that never entered the journal. The job stays out of recovery until the journal accepts it. Log still shows the rejection, and already-committed transfers still publish progress and Stop immediately. [Before](../Build/Benchmarks/unified-job-log-2026-11-26/rejected-before.log) · [After](../Build/Benchmarks/unified-job-log-2026-11-26/rejected-after.log)


## Supplemental Category slots

Orchestrator Gemini 4 Neon Extra High accepted read-only turn 29 on `73002c6..3656a89`. The review request is step 1767. It covers native template interchange, storage and qualified metadata, transfer replay, and the editor's scope and persistence. The completed answer was recorded at step 1925. It identified legacy IIM whitespace that could shift a slot, qualified blanks that could block unrelated edits, inherited metadata readers that could lose categories, and divided application state in the template editor. It verified the v11 and v12 replay separation. [Request receipt](../Build/Benchmarks/supplemental-category-slots-2026-11-26/neon-review-acceptance.json) · [Completed review](../Build/Benchmarks/supplemental-category-slots-2026-11-26/neon-review.md)

The follow-up normalized blank inherited IIM positions, retained qualified single-space XMP items during unrelated edits, and now rejects a blank Set on export. Added tests for malformed or competing XMP in classic TIFF, HEIF, AVIF, and CR3. The new Numbered Slots control keeps each draft dormant when switching modes. Checking a slot after suspending the field applies that slot alone, and the summary names its Clear operations. A PNG fixture with an invalid rating retained its unaffected category through the existing ImageIO fallback. ImageIO dropped the qualifier in the attempted qualified PNG fixture, so that case still needs a reproducible test. Tail trimming and the preview of physical IIM gaps remain open. [Legacy whitespace regression](../Build/Benchmarks/supplemental-category-slots-2026-11-26/legacy-whitespace-focused.log) · [Qualified placeholders](../Build/Benchmarks/supplemental-category-slots-2026-11-26/qualified-placeholder-focused.log) · [Numbered controls](../Build/Benchmarks/supplemental-category-slots-2026-11-26/numbered-slot-controls-tests.log)

## JPEG and RAW compatibility review

Orchestrator Gemini 4 Neon Extra High completed **JPEG and RAW Compatibility Review** in the local checkout. It reviewed the working tree against the compatibility plan and benchmark evidence, then ranked fixture additions.

| Finding | Qualification response |
| --- | --- |
| Adobe XMP can normalize language qualifiers and discard the `xmp:Thumbnails` property during packaging. | Compare equivalent language alternatives by language. Treat a change to unrelated metadata as a specific sidecar fallback. Verify both paths on disposable files. |
| MPF offset fields can change even when the primary JPEG is the same length. The legacy Sony layout also contains a stale primary size. | Gate clean MPF structural edits on the actual changes. Preserve the Sony index, compressed data, and auxiliary image boundaries during fixed-position writes. Keep the separately verified Pixel HDR repair distinct. |
| The helper's synchronous camera-facts path can block cooperative Swift tasks, and an expired request can affect a following decode. | Keep both the request deadline and single-request limit. Verify scheduler responsiveness, expiry, and helper failure without opening RAW writers. |
| EXIF-bearing HDR and MPF photos have narrower resize coverage than the generated fixtures. | Add real camera or phone samples. Leave opaque camera metadata fixed in place until a self-contained layout is verified. |
| Stereo MPO projection requests differed between Review and transfer templates. | Use the sidecar route in both, with the original MPO unchanged and no projection attempted. |
| The current matrix heavily favored older RAW bodies and landscape X3F samples. | Prioritize current Apple ProRAW, Nikon High Efficiency NEF, real ISO-only HDR JPEGs, and portrait Sigma captures. Broaden RAW variance with Fujifilm RAF and Panasonic RW2, and check progressive, restart, Adobe RGB and YCCK JPEGs. |

Neon also flagged stripping zero bytes from UTF-16LE or UTF-32LE packets. JPEG XMP storage specifies UTF-8. The writer scope stays with that specification. Vendor reopening of the four changed CR2, ORF, and PEF originals remains a release gate. [Adobe XMP specification](https://developer.adobe.com/xmp/docs/xmp-specifications/) · [Compatibility evidence](jpeg-raw-compatibility.md) · [Fixture matrix](jpeg-raw-fixture-matrix.md)

## Metadata consistency review, December 17, 2026

The installed Antigravity Orchestrator reviewed the phase diffs and test evidence in read-only planning mode. Reviews used inline diffs without tool permissions. The initial stdin request produced no critique because a command needed permission. The local Swift results below are independent of the reviews.

### Source order and destinations

Orchestrator reviewed the changes in `296d672`. The targeted serial rerun passed 73 core tests and 139 app tests, including all six read orders against seven destination choices. A parallel run had two sidebar assertions in a single Ingest test. The serial run passed both cases.

The review identified an image-first save that could publish a sidecar before proving that the leading image can represent the edit. Review and transfers now check that projection before publication. Location safety now considers unreadable sources through the first stored record and prevents lower-priority sidecars from masking conflicts between embedded locations. Transfer replay passes its stored reader version through ordered reads. Batch uses its recorded read order even when a place report must be obtained during preparation.

The reviewer questioned creator identity validation. Current readers pass this field through the protected append dictionary. Only older reader versions used the separate creator identity argument. Older journals retain their original resolver.

### Creator Details

Orchestrator reviewed `026df0e` after 36 core tests and 199 app tests passed. Its review identified inconsistent lists of editable creator rows and a possible collision with Keep Incoming. The form and edit handler now share the row list. Preserved fields stay with their rule controls. Success resets the Creator Details rows and their baselines without removing unsaved assignment values. A test covers empty credit rows in a legacy layout and an opt-out across save and a Settings change.

The reviewer also raised a date alias concern. Field copying already propagates the variable style to an empty form. When mixing native and imported variables, the form converts the imported capture date alias to `{shot}` before combining them. The regression test checks both meanings of `{date}`.

### Editing coordination

Orchestrator reviewed the working diff leading to `401ce80`. Its findings covered Untag All, blocked writes, changes to the read order during a pending tag, queued corrections and auto-advance after switching tabs. The coordinator registers the original targets before the first read and orders overlapping requests. It keeps unrelated requests independent and leaves image and sidecar work on the existing writers. The initial approach allowed later corrections to replace a waiting rating or color. The follow-up below removes replacement and preserves every accepted edit. Optimistic values stay separate from verified marks.

Untag All reads unknown tags before checking write access and checks only the photos that need changing. An unreadable entry is reported without canceling unrelated drafts. Deferred requests check the lease, file versions, trash, history and draft state. A read under a former priority cannot populate the current tag cache. Auto-advance checks the active tab and original targets. The existing selection departure confirmation remains in control of deferred selection edits.

The first targeted run identified a delay for explicit commands with a known display state. The first full run exposed four tests that assumed a cold tag was already loaded. The warm tests now wait for the reader and the cold tests check pending work and verified results. Reruns passed, including an existing JPEG tag followed by a toggle, a rating and navigation, two toggles before a read, and a deliberately delayed caption with a second photo free to save.

### Initial Release comparison

Compared `5e460ec` with the integrated changes on the same Mac. Six alternating baseline and candidate pairs ran the identical opt-in `MetadataReliabilityBenchmarks` test in fresh Release processes with testing enabled. Each process generated 2,000 local 640 × 480 JPEGs, moved focus 500 times, issued 200 alternating star and color commands, then edited 60 captions. All 520 destination checks per run passed. Both the JPEG and the sidecar were reopened for each edited photo.

| Measure | Baseline | Candidate | Change |
| --- | ---: | ---: | ---: |
| Navigation, median | 0.01154 ms | 0.01104 ms | −4.3% |
| Mark command, median | 0.04688 ms | 0.04575 ms | −2.4% |
| Caption edit, median | 0.19092 ms | 0.18546 ms | −2.9% |
| Navigation, p95 | 0.01613 ms | 0.01600 ms | −0.8% |
| Mark command, p95 | 0.09340 ms | 0.09292 ms | −0.5% |
| Caption edit, p95 | 0.29188 ms | 0.29542 ms | +1.2% |
| Remaining mark saves | 551.98 ms | 562.50 ms | +1.9% |
| All mark work | 570.09 ms | 580.92 ms | +1.9% |
| Remaining caption saves | 119.41 ms | 115.31 ms | −3.4% |
| All caption work | 179.41 ms | 173.34 ms | −3.4% |
| Peak process RSS | 70.57 MB | 70.79 MB | +0.3% |

Each cell uses the median across six processes. The largest mark drain increase was 16.4% in pair two. The other five changes ranged from −5.1% to +3.4%. No measure slowed by over 5% in more than one pair. These times cover workspace commands, background saving and peak process memory before readback. Onscreen rendering, physical key latency and external drives remain unmeasured.

To reproduce, use the same test source in both trees. Build each with `swift build -c release --build-tests -Xswiftc -enable-testing` and alternate `SLUG_METADATA_BENCHMARK=1 swift test -c release --skip-build --filter MetadataReliabilityBenchmarks`. The comparison packages retained all production sources and only the benchmark and workspace test helper in the app test target.

### Integration checks

The initial integrated serial `swift test --no-parallel` run passed 205 XCTest cases and 1,413 Swift Testing tests. The runners skipped 12 and 41 respectively, including optional camera, live handoff and opt-in performance cases. The project camera checker confirmed all seven required tests with disposable copies of Sony ARW, Canon CR3, Nikon NEF and Pentax DNG fixtures. The Release comparison above exercises the opt-in workload separately.

The Orchestrator CLI selected `gemini-pro-orchestrator-neon`. It did not accept an explicit effort flag for this model. Each prompt requested Gemini 4 Neon Extra High. The CLI did not independently confirm the planner effort.

### Integration review and ordered edits

Orchestrator reviewed the combined diff through `97d4e41`. It reported truncation in the final documentation. Its overlapping group case reproduced during a blocked caption save. A rating of 4 on photo A, 5 on A and B, and finally 2 on A incorrectly left 5 on both. An intermediate fix limited correction replacement to adjacent requests. David then specified that each accepted mark must be written in order. The final implementation removes both replacement before writing and cancellation of pending image writes for corrections.

A gated test reads the sidecar and JPEG before each of five consecutive image publications. Undo tests restore each prior value and preserve the original group. The first follow-up failed Undo after an intervening group because the earlier command acquired its history position too late. The coordinator now reserves that position when the edit is accepted. Another test caught auto-advance following an earlier view during a correction. Navigation now uses the latest displayed request. A deferred tag refresh also updates the filtered results if no write is required. Showing a provisional tag in the filter could move focus before auto-advance. The badge appears immediately and the filter changes with the resolved operation.

The reviewer suggested that a strict JPEG copy might reject a conflict with an excluded sidecar. The existing planner adds that sidecar to the job. A test proves that a sidecar-first conflict is rejected, while JPEG-first writes the requested edit and copies the unchanged sidecar byte for byte.

Enabling the image publication journal callback in the 42-case matrix exposed four failing image-first orders. During a recoverable image-only save, verification compared the first image against a stale sidecar. Each publication now checks its own embedded fields and the sidecar revision. The complete capture is verified in the planned read order.

### Cache comparison

The opt-in `SLUG_CACHE_BENCHMARK=1` test compares separate Ingest and sidecar workloads in six alternating pairs of Release processes. The uncached build skipped lookup and storage in `TransferDraft.cachedRules` and disabled reuse in `XMPStore.emptyLiteralSidecarCache`. The two test bodies run independently. The Ingest test has no photo writes. The XMP test has no Ingest rule lookups. Both versions validate the same outputs.

| Workload | Without reuse | With reuse | Median reduction |
| --- | ---: | ---: | ---: |
| 500 assignment changes with eight form reads each | 3,343.66 ms | 438.88 ms | 86.9% |
| 1,000 identical four-star edits on absent sidecars, including disk publication | 968.09 ms | 847.80 ms | 12.4% |

Both caches were faster in every pair and remain enabled. The smallest improvements were 86.8% for Ingest and 8.8% for XMP. The sidecar measurement includes projection preparation and excludes JPEG embedding. The test reopens all 1,000 sidecars after timing.

### Follow-up review

Orchestrator reviewed the additional changes for ordered writes, the progress popup, cache measurement and image verification. I checked all three findings against the complete source and tests.

- The diff omitted the existing cleanup in `saveRequestedMarks`. On failure it marks all unfinished requests as failed, settles each queued individual action and leaves the original action to its owner. The failure test verifies that the queued label settles and the group rating remains undoable.
- The suggested split of explicit tags cannot occur. The independent group path requires `!readsTags`. Both explicit tag values and a toggle set `readsTags` to true. Group tags retain their shared decision and Undo.
- The rating presentation flag suppresses a second navigation while a previous rating already owns that movement. Every correction updates the displayed mark on acceptance and remains in the write queue. The tests cover the newest requesting view, a filter change, and returning to a frame while an earlier save is still active.

The shared mark reader initially missed a second explicitly supplied raster when its primary was also a JPEG. Both JPEGs now participate in order. The previous test expected an absent label to inherit but an absent rating to stay missing. It now checks that both fields inherit, with explicit clears still stopping fallback.

### Navigation check after ordered publication

I compared `cf6dd0c` with `5e460ec` on the same workload. The first six pairs showed navigation p95 up 6.1%. In six more pairs with the build order reversed, it was up 4.4%. Across all twelve, the median of the run p95s moved from 14.875 to 16.000 microseconds (+7.6%). Median navigation was nearly unchanged (+0.2%). Peak RSS fell 2.8%. Total mark time rose 2.3% and total caption time fell 0.1%.

Each focus move checked the current capture even when no caption timer existed. Observing the entire autosave dictionary also put progress tracking on the path through navigation. The follow-up returns immediately when that dictionary is empty. The progress popup observes a change counter and reads the IDs only when needed. Debounce timing and write order are unchanged.

### Navigation results and label checks

The sixth Orchestrator review found no new ordering or popup issue. It raised a possible fallback from an unreadable sidecar label to an old Photo Mechanic color class. `owns(.label)` is true for an unreadable property, and the resolver returns an empty label in that case. I extended the existing clear test with a malformed label, a stale numeric class and a JPEG with a different embedded label. The lightweight and full readers both returned an empty display label. The inspector reported the sidecar write error. The observer check also confirmed that `isWriting` reads the observable entry’s `isPending`, while changes to the set of writes update the popup counter.

The full serial run passed 205 XCTest and 1,417 Swift Testing tests, with 12 and 42 skipped respectively. The project camera checker verified all seven required tests. I reran the extended sidecar test separately. The AppKit warning about a reentrant table delegate appeared in the folder outline tests. I reproduced it on the unchanged baseline with all four cases of `nativeOutlineDisclosesDeepOpenAndFavoriteTreesWithoutOpeningThem` passing.

I repeated the 2,000-photo Release comparison after the navigation change. The baseline ran first for six pairs, then the candidate ran first for six. All 12,480 file readbacks passed. The values below are medians of the per-process measurements.

| Measure | Baseline | Candidate | Change |
| --- | ---: | ---: | ---: |
| Navigation, median | 0.01135 ms | 0.01050 ms | −7.5% |
| Mark command, median | 0.04100 ms | 0.04273 ms | +4.2% |
| Caption edit, median | 0.17467 ms | 0.17177 ms | −1.7% |
| Navigation, p95 | 0.01529 ms | 0.01469 ms | −4.0% |
| Mark command, p95 | 0.07394 ms | 0.07540 ms | +2.0% |
| Caption edit, p95 | 0.26150 ms | 0.25271 ms | −3.4% |
| Remaining mark saves | 441.40 ms | 449.47 ms | +1.8% |
| All mark work | 457.34 ms | 465.24 ms | +1.7% |
| Remaining caption saves | 100.78 ms | 97.79 ms | −3.0% |
| All caption work | 157.14 ms | 153.10 ms | −2.6% |
| Peak process RSS | 70.26 MB | 68.32 MB | −2.8% |

### Mark command investigation

The median mark command rose by 1.73 microseconds across runs. Comparing within pairs, seven of twelve were over 5% slower. I repeated the twelve pairs with the order reversed. The second set showed median and p95 mark commands up 5.4% and 16.5%. Across all 24 pairs the p95 moved from 73.94 to 80.65 microseconds (+9.1%). Total time to finish the 200 mark saves rose 1.7%.

I traced the main-thread submission path. A mark could read the same pending rating three times, and every surface read the active tab and focus to decide whether Preview should advance. The next change reuses the pending request and the per-photo display entry, checks the view before reading focus and skips clearing a missing error. The FIFO, Undo receipts and immediate badges stay in place.

### Final integration

The seventh Orchestrator review found no reproducible defect in the navigation and mark changes. I checked its assumptions outside the diff. The inspector and command state observe `MetadataEditSession.hasScheduledAutosave` per photo. The popup observes the shared pending IDs. Tag updates mutate the existing mark entry, and clearing an absent error has no side effects. The final serial run passed 1,622 tests with 54 skipped, including a pass for the expanded malformed label test. All seven required camera tests passed again.

Twelve final Release pairs compared the optimized source with `5e460ec` on the same generated 2,000-photo workload. Each build went first six times. The candidate and baseline used identical test sources. Every JPEG and sidecar check passed across 24 processes, totaling 12,480 verified destinations.

| Measure | Baseline | Candidate | Change |
| --- | ---: | ---: | ---: |
| Navigation, median | 0.01108 ms | 0.01075 ms | −3.0% |
| Mark command, median | 0.04567 ms | 0.04377 ms | −4.2% |
| Caption edit, median | 0.17829 ms | 0.17523 ms | −1.7% |
| Navigation, p95 | 0.01561 ms | 0.01477 ms | −5.3% |
| Mark command, p95 | 0.08258 ms | 0.07733 ms | −6.4% |
| Caption edit, p95 | 0.24885 ms | 0.24442 ms | −1.8% |
| Remaining mark saves | 460.74 ms | 472.97 ms | +2.7% |
| All mark work | 478.46 ms | 489.76 ms | +2.4% |
| Remaining caption saves | 100.92 ms | 98.76 ms | −2.1% |
| All caption work | 158.36 ms | 154.71 ms | −2.3% |
| Peak process RSS | 70.52 MB | 68.56 MB | −2.8% |

These are medians across the twelve runs per build. The first pair was slow for both, especially the baseline. Excluding that pair as a sensitivity check, mark command p95 improved 7.3% and total mark time increased 1.1%. No repeatable regression over 5% remained. These tests measure command processing and saving on local storage. They do not measure display rendering, physical keyboard latency or external drives.

Local evidence on the test Mac is under `Build/Benchmarks/metadata-reliability-2026-12-17/`. It includes the per-run measurements, cache trials, full test output and seven review reports.

## External editor, Copy Photos and Log review, December 17, 2026

The installed Antigravity Orchestrator reviewed the proposed changes with the 172-test results. A second read-only review covered the fixes with 174 focused tests and the Mac interface results. Both reviews used inline diffs. We checked the findings against the full source and exercised the failure cases with disposable files.

| Finding | Result |
| --- | --- |
| A focused refresh could hide a save error while choosing an editor. | Reproduced before and during the picker. Check the selected originals before presenting it. A failure reported for a matching photo during the request blocks delivery even if a refresh clears the message. Other photos and later retries remain independent. |
| A retry with the same error text could go unnoticed. Changing Files to Send could also change the originals mid-request. | Reproduced both in tests. Record each failure and keep the file choice and photos from the original command. A new preference takes effect on the next command. |
| Return on an unchanged parent path could start Copy. | Reproduced on macOS. Return in the path field confirms the folder. Folder Name takes initial focus so a saved template still works with Return. Tests cover a corrected invalid path and verify the copy against the original. |
| The editor chooser could attach to the current key window instead of Settings. | Normal cancellation worked before the change. The button now uses its own window. A native test opens, cancels and reopens the Settings sheet. |

The test suite also covers a missing picker window, unavailable editor, replaced original, pending embedded caption, duplicate command and stale picker response. Editor launch tests use a substitute launcher. No photos were sent to a third-party application.

The final serial Swift package run passed 1,630 tests with 54 skips, including optional live integrations and unavailable fixtures. All seven required camera checks passed. The ten selected interface tests passed in Release before the last two editor changes and in Debug on the final source. One skipped test also passed separately with the local macOS test receiver. It decoded all three generated JPEGs in both Open in Place and Move. The test verified the paths, XMP companions and Undo. The debug runner reported a thread priority warning while XCTest queried the macOS Services menu. Its stack went through AppKit data detection and XCTest accessibility inspection.
