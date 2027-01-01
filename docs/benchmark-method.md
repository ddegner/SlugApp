# Slug: performance checks

**Benchmark method and historical results.** Use the [assignment measurements](verification-checklist.md#measure-a-whole-assignment) to decide what to measure. The timings below describe specific test runs. Some links point to local benchmark artifacts.

The project includes a Release command-line benchmark for folder discovery and decode. It calls the same `PhotoLibrary` and `MediaPipeline` types as the app. The resulting times measure app-core work before display.

## Run the core benchmark

Run these commands from the project directory.

```sh
tools/with-build-lock swift build -c release --product FrameReviewBenchmark
benchmark="$(swift build -c release --show-bin-path)/FrameReviewBenchmark"
fixtures="$(mktemp -d /private/tmp/frame-review-benchmark.XXXXXX)"
"$benchmark" generate "$fixtures/working-2000" 2000
"$benchmark" generate "$fixtures/stress-10000" 10000
"$benchmark" measure "$fixtures/working-2000" 3
"$benchmark" measure "$fixtures/stress-10000" 3
```

The generated folders contain distinct JPEG files using twelve repeatable 1800 × 1200 color patterns. For a camera workload, point `measure` at a disposable copy of a real fixture folder. The benchmark reads the folder and stores its disposable preview cache under the system temporary directory. The default chooses paired JPEGs when both files exist, as the app does. Append `--embedded-raw` to exercise the RAW member instead.

Each trial creates a new media pipeline and empty app-owned cache. The macOS file cache may already contain the fixture bytes, especially immediately after generating the folder or repeating a trial.

| JSON field | Meaning |
| --- | --- |
| `firstResultsMS` | Folder-open request to the first capture batch delivered. |
| `scanCompleteMS` | Folder-open request to the completed scan delivered. |
| `viewport` | First thumbnail and completion of up to 24 concurrent visible thumbnail requests at 384 pixels. Includes enumeration before the first batch. |
| `uncachedSequentialFit` | Request-to-decoded-image median, p95, and maximum for up to 40 distinct fit requests at 1600 pixels. The requests simulate forward navigation without a keyboard, renderer, or prefetch. |
| `repeatedSequentialFit` | Repeat of the same sequence in the same pipeline, including cache hits. |
| `processPeakResidentBytes` | Whole-process peak over all trials. |

The report includes the number of successful decodes. Use those counts alongside latency, especially with RAW formats. The synthetic JPEG test covers folder size and request overhead. Camera fixtures exercise decoding cost and preview availability.

## Local Release results

Three trials per folder on the Apple silicon Mac running macOS 27.2.1. The table reports the median of each timing across the three trials and the peak resident memory of the benchmark process for each folder. All trials returned 24 of 24 thumbnails and 40 of 40 fit previews on each pass.

| Synthetic JPEG files | First capture batch | Scan complete | First decoded thumbnail | 24 thumbnails completed | Uncached fit p95 | Process peak |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 2,000 | 33.7 ms | 53.8 ms | 37.2 ms | 70.8 ms | 17.9 ms | 331 MiB |
| 10,000 | 151.3 ms | 251.2 ms | 154.2 ms | 187.8 ms | 18.0 ms | 358 MiB |

## Reference app comparison

Use the same authorized files, APFS volume, Mac, display refresh rate, viewer dimensions, filename-ascending sort, and unfiltered scope in both apps. Use the 2,000- and 10,000-JPEG fixtures for folder scale. Run a separate paired-camera workload with at least 41 distinguishable captures. Set the reference app to Combined Images and Slug: to prefer paired JPEG. Check that both show one capture per pair and the same JPEG pixels at fit before timing. Record any sharpening or image-quality difference that cannot be matched.

Alternate app order across paired runs. Record first visits and same-session repeats separately. Keep both apps on the same OS file-cache conditions as far as possible without clearing user data. For folder open, time final picker confirmation to the first correct thumbnail and to the first 24 correct thumbnails in a matched viewport. For Preview, step 40 files with Right at a 250 ms cadence and score first correct image pixels, late or skipped images, and p95 step latency. Record the settled fit separately if an app shows a smaller draft first.

Use a window-scoped recording and the actual timestamps of complete frames. Put input timestamps on the same clock as those frames before reporting input-to-pixel latency. Report the observed capture cadence, which can vary even when ScreenCaptureKit is configured to allow 120 updates per second. During scrolling, measure frame gaps and blank-tile occupancy independently. Compare at the same approximate number of screenfuls per second. Use Instruments Animation Hitches to investigate delays and Activity Monitor for process memory while verified ingest is running.

`FirstThumbnailLayerAssignment` marks an AppKit layer assignment. `PreviewDecodeTask` measures a preview task through state assignment, cancellation, or failure. These signposts aid diagnosis. The comparative gate uses visible image pixels and an input timestamp on the same clock.

The current paired Preview calibration used signed Slug: source `651b91a` and the Camera Bits reference app (2026.6 build 9175). Both showed the same 1,800 × 1,200 RAW+JPEG pair in Fit at a 2,056 × 1,290-point window size. The observer verified 40 non-repeating Right events and 41 ordered image states in each app. The fixture’s 96 files matched their recorded SHA-256 hashes. These captures establish the image sequence for the later timed trial. [Calibration traces and verification](../Build/Benchmarks/main-perf-2026-11-26/paired-preview-651b91a)

## Sidecar reads during review

An optimized comparison on 2,000 and 10,000 generated captures tested complete, missing, and mixed sidecars. Opening the XMP directly reduced the median 16-capture batch p95 by 7–14% across the six cases. Total metadata read time fell by 5–18%. All 192 runs produced the same ordered rating and label values for the corresponding corpus. The first warmed batch improved in five of six cases. The production reader retains the SHA-256 and before-and-after file checks. These timings cover rating and color-label loads, including sorting and filtering. Thumbnail presentation is measured separately. [Method, timing table, and raw runs](../Build/Benchmarks/review-mark-io-2026-11-25)

A follow-up compared the permission-retry reader with the previous direct reader on the same six fixture cases. Ordered result hashes matched in all 48 runs. The 16-capture p95 fell in four cases, by 1–8.5%, and rose by less than 1% in the two others. These are warm-cache actor timings. [Follow-up method and raw runs](../Build/Benchmarks/review-mark-io-2026-11-25/reauthorization-followup)

## Capture-date sorting and card scanning

Capture Date sorting now reuses two formatters in the folder worker. The optimized comparison measured 1,045 to 851 ms for 2,000 generated EXIF JPEGs and 5,296 to 4,278 ms for 10,000. All 24 runs produced the same dates, including explicit offsets, local times, and modification-time fallbacks. The timings cover loading the dates used by the sort.

The recursive Ingest scanner now groups image and companion files while walking the tree. Across two nested layouts and one broad root, matched scan totals fell by 2.3–4.5%. All 54 runs returned the same captures and companions. Removing the root pre-list by itself had a variable effect. The tests also checked skipped folders, symlinks, and root errors. [Harness, fixture checks, and raw timings](../Build/Benchmarks/card-capture-dates-2026-11-25)

## Repeat Copy

Run `FrameReviewBenchmark measure-copy numbered 3` and `FrameReviewBenchmark measure-copy matched 3` with the Release binary. Each trial uses a fresh journal and checks the expected count of already-present files before confirming and running Copy. The numbered fixture has 24 RAW/JPEG/XMP groups and two conflicting alternatives per capture. It uses 16 MiB RAW and 256 KiB JPEG payloads. The matched fixture has 1,000 groups of small RAW/JPEG/XMP payloads to expose verification and journal overhead. These synthetic byte files exercise transfer paths without image decoding.

Six trials per workload and build ran on internal APFS under macOS 27.2.1, in baseline, candidate, candidate, baseline order. The baseline uses `1d9358a` with the same benchmark command. Values are medians in milliseconds. [Raw timings](../Build/Benchmarks/repeat-copy-2026-11-26)

| Workload | Preview before / after | Confirm before / after | Run before / after |
| --- | ---: | ---: | ---: |
| 24 numbered captures | 948 / 505 | 10 / 10 | 147 / 24 |
| 1,000 already-present captures | 934 / 857 | 236 / 239 | 5,792 / 977 |

Preview checks the sizes of existing companions, then verifies smaller files before larger ones. Copy commits up to 32 verified, already-present completions in one journal transaction and reports completion after commit. Normal writes still verify and record every published file. The app still validates the source, destination, and companions during execution. These are app-core timings on internal APFS.

## Contact Sheet thumbnail work while hidden

An eight-JPEG publication in each native window state measured thumbnail submissions with Preview in front. The baseline submitted eight visible loads and eight prefetch requests while the Contact Sheet was open, minimized, or closed. The update kept the open-window counts and reduced both hidden states to zero. All eight visible loads ran after each hidden window returned. The signed release also reopened on a frame chosen 926 positions away while minimized and displayed a same-path replacement after close and reopen. [Method, request trace, and signed release checks](../Build/Benchmarks/grid-visibility-2026-11-25)

In a 10,000-photo Picks pass, the hidden Contact Sheet previously applied 40 collection snapshots for 40 removals, with a median native snapshot cost of 7.6 ms. It now applies zero during culling and one on return. Preview showed all expected photos before the following press in both hidden states. The warmed open-window repeat also showed all 40 photos on each build. An initial open-window run varied, so the comparison reports both sets of timings. [Pixel traces, snapshot counts, and repeat results](../Build/Benchmarks/filtered-cull-snapshots-2026-11-25)

With the Contact Sheet visible, updating the existing snapshot for a single verified deletion reduced median snapshot work from 9.10 to 6.21 ms in an optimized AppKit harness. The p95 went from 10.43 to 7.47 ms. All 240 timed removals and 24 supplemental cases preserved order. The measurement covers the controller's synchronous work. [Method, phases, and raw samples](../Build/Benchmarks/visible-grid-deletion-2026-11-25)

## Short concurrent ingest soak

An optimized core-only test ran for 175 seconds against 10,000 generated JPEGs while issuing fit, viewport, and canceled prefetch requests, rescanning five times, and verifying four APFS copy waves. It completed 4,085 fit requests, 45,360 visible thumbnail requests, and all 1,024 copies without an error or hang. Fit-preview p95 was 24.3 ms overall and 29.4 ms across 139 requests overlapping copy work. Thumbnail p95 was 36.9 ms. Peak RSS was 299 MiB. This exercise used single-destination copies and synthetic JPEGs to measure core latency and memory. The [GUI soak](#one-hour-gui-soak) exercised the signed app and two destinations.

## Flat-folder scan after the design review

An alternating before-and-after Release probe used 15 timed trials per version on each of the same warm JPEG folders. The revised scanner groups by the filename stem and normalizes its containing path once.

| JPEG files | First capture batch, before / after | Scan complete, before / after |
| --- | ---: | ---: |
| 2,000 | 34.31 / 18.88 ms | 52.98 / 35.61 ms |
| 10,000 | 156.67 / 84.61 ms | 253.38 / 173.95 ms |

These are scanner timings, with natural order and pairing preserved. They measure the change across app builds.

## Release check after the Neon review

Five trials of the same 10,000-JPEG folder used a fresh preview cache per trial. The median first capture batch arrived at 86.8 ms. The first thumbnail decoded at 90.3 ms and all 24 viewport thumbnails at 124.0 ms. The median of the trials’ uncached fit-preview p95 timings was 19.2 ms. Peak process memory was 362 MiB. Every trial decoded all 24 viewport thumbnails and all 40 fit previews on both passes. The signed GUI separately showed the expected frames after scrolling, reversing sort, and stepping through a later viewport. See [local verification](verification.md) for the interaction checks.

## Paired preview pilot

On November 24, 2026, the signed Release build and the Camera Bits reference app (2026.6 build 9175) each stepped through 40 fit previews from the same APFS folder. The controlled 48-capture fixture used one public Sony ARW copied under distinct names and generated 1,800 × 1,200 JPEG companions with different center colors. Both apps showed one item per pair in filename order. The outer windows were both 2,056 × 1,290 points. Viewer chrome and color rendering differed.

A window-scoped ScreenCaptureKit stream sampled the photo area. A passive listener recorded the target process’s Right key timestamps. The analysis aligned both clocks and tracked the first sampled frame showing each expected image. One forward pass established each app’s ordered color sequence. A separate warmed pass in reverse app order independently matched that sequence in both apps. Both apps showed all 40 requested images in order. [ScreenCaptureKit frame timestamps](https://developer.apple.com/documentation/screencapturekit/scstreamframeinfo/displaytime)

| Pass | Slug: median | Reference app median | Slug: p95 | Reference app p95 |
| --- | ---: | ---: | ---: | ---: |
| First forward pass | 122 ms | 226 ms | 158 ms | 315 ms |
| Warmed repeat | 123 ms | 215 ms | 166 ms | 268 ms |

The warmed run used a target cadence of 250 ms. Measured median key spacing was 257 ms for Slug: and 258 ms for the reference app. Slug:’s warmed p95 was 38% lower in this fixture. The effective window-capture sampling interval was about 43 ms in both apps during the warmed repeat, despite a display mode reporting 120 Hz. The first reference app pass had more variable input pacing, with ten images appearing after the following key event. The warmed repeat had zero such occurrences in either app.

This pilot measures synthetic paired-JPEG stepping through the window server. Broader camera fixtures and physical disconnect recovery remain open. [Probe, raw captures, and analysis](../Build/Benchmarks/paired-preview-2026-11-24)

## First viewport comparison

On November 24, 2026, the signed Slug: build and the Camera Bits reference app (2026.6 build 9175) opened the same 2,000- and 10,000-JPEG fixtures on APFS. Each trial used fresh cloned paths. Each app started with an empty workspace or contact sheet, filename ascending, and no filters. The first app alternated within each folder size. The macOS file-cache state was uncontrolled.

The viewport used the common five-column grid. A new contact sheet in the reference app reset its per-sheet size to the existing default of 7, so 15 fully visible candidate cells were scored in both apps. The Slug: window was 2,056 × 1,290 points and the reference app window was 2,034 × 1,268 points. Thumbnail width was roughly 280 points in both layouts. Each of the 15 sample positions had to match its calibrated synthetic photo color in two consecutive captured frames. The analyzer marks the first of those frames. Both apps’ starting grids had zero matches, and the destination folder and file count were verified separately.

macOS draws the folder picker in a separate process. The app-scoped listener missed the final action in both pilots. The capture probe bracketed picker disappearance using the specific Quartz window ID and recorded the first matching WindowServer pixels on the same clock. The reported intervals reflect uncertainty in the picker timestamp. Window samples around the transition were roughly 41 to 51 ms apart. [AppKit picker behavior](https://developer.apple.com/documentation/appkit/nsopenpanel) · [Quartz window lookup](https://developer.apple.com/documentation/coregraphics/cgwindowlistcreatedescriptionfromarray(_:))

| Fixture | Slug: first thumbnail | Reference app first thumbnail | Slug: first 15 | Reference app first 15 |
| --- | ---: | ---: | ---: | ---: |
| 2,000 JPEGs | 193–286 ms | 488–773 ms | 193–286 ms | 622–906 ms |
| 10,000 JPEGs | 136–318 ms | 611–839 ms | 206–395 ms | 675–903 ms |

The table shows medians of the two lower and upper bounds per app and folder size. Slug:’s upper bound for the first 15 sampled thumbnails was below the reference app’s lower bound in all four paired runs. [Probe, eight captures, and analysis](../Build/Benchmarks/first-viewport-2026-11-24)

### Native Open click to 24 thumbnails

The signed Slug: 0.1.0 build and the Camera Bits reference app (2026.6 build 9175) each opened two fresh clones of the 2,000- and 10,000-JPEG folders. App order alternated within each size. Both showed filename-ascending six-column grids with four rows of visible photos. The rendered image width was approximately 240 points in Slug: and 257 points in the reference app, with different spacing and application chrome. The OS file-cache state was uncontrolled.

The passive probe recorded the final mouse-down and mouse-up at each app’s verified AppKit picker-service process, scoped to the exact Open-button rectangle and visible picker window. The WindowServer stream sampled 24 independently calibrated image positions. Each scored color had to match in two consecutive complete samples. The interval begins at the preceding nonmatching sample and ends at the first matching sample. Native folder and count readback verified both fixtures. [Probe source, calibration, native input and screen samples](../Build/Benchmarks/open-click-viewport-2026-11-24)

| Fixture | Slug: first thumbnail | Reference app first thumbnail | Slug: first 24 | Reference app first 24 |
| --- | ---: | ---: | ---: | ---: |
| 2,000 JPEGs | 687–731 ms | 1,061–1,101 ms | 731–771 ms | 1,170–1,209 ms |
| 10,000 JPEGs | 724–768 ms | 1,483–1,522 ms | 857–901 ms | 1,592–1,632 ms |

Times are from mouse-up. The table shows medians of the lower and upper bounds from two runs per app and size. Slug:’s upper bound was below the reference app’s lower bound for both milestones in all four paired runs. The smallest observed margin was 284 ms for the first thumbnail and 355 ms for all 24. These timings include system-picker handling and app rendering. The lower bounds on how long Slug:’s picker remained visible after mouse-up ranged from 417 to 604 ms. Separate app signposts are needed to attribute the time around picker completion. [Per-run timings and signed build identities](../Build/Benchmarks/open-click-viewport-2026-11-24/summary.json)

### Current signed build at 15 thumbnails

The signed Slug: build from `e0920dc` and the Camera Bits reference app (2026.6 build 9175) each opened a fresh APFS clone at both sizes. Both windows were 2,056 × 1,290 points at 2×. The files in the first three rows had matching names and SHA-256 hashes. Both layouts had five columns, with different row spacing. The reference app started on an empty tab. Slug: started on a three-photo control folder. Both starts had zero matches against their independently captured reference positions.

| JPEGs in folder | App | First sampled thumbnail | All 15 sampled thumbnails |
| ---: | --- | ---: | ---: |
| 2,000 | Slug: | 1,418–1,539 ms | 1,418–1,539 ms |
| 2,000 | Reference app | 2,866–2,963 ms | 3,053–3,153 ms |
| 10,000 | Slug: | 1,206–1,301 ms | 1,301–1,392 ms |
| 10,000 | Reference app | 2,958–3,056 ms | 3,056–3,157 ms |

The bounds run from the native Open mouse-up to the transition between the last nonmatch and the first of two confirming frames. All four passed receiver validation and native destination and count readback. The reference app ran first at 2,000 and Slug: ran first at 10,000. Each size had one pair of runs. The timings include folder chooser handling, and the OS file cache was uncontrolled. The release comparison still needs matched 24-thumbnail timings, sustained Preview stepping, and matched scrolling under Ingest. [Method, scored traces, and screenshots](../Build/Benchmarks/main-perf-2026-11-26/README.md)

### Current 24-thumbnail Slug: baseline

The same signed build completed two timed opens per folder size with six columns at 246 points. All 24 sampled thumbnails appeared after 1,610–1,725 ms and 2,000–2,113 ms in the 2,000-JPEG trials, and after 1,722–1,833 ms and 2,095–2,201 ms in the 10,000-JPEG trials. These are Open mouse-up to sampled-pixel bounds, including the chooser. The reference app passed at thumbnail size 6. Its Open command used the default size of 7 in a new sheet even after the preceding sheet was set to 6. Timed results for the reference app remains pending. [Raw traces, calibration, and screenshot](../Build/Benchmarks/main-perf-24-2026-11-26/README.md)

### Matched viewport after the unified Log

Slug: signed Release `7acf563` and the installed Camera Bits reference app (2026.6 build 9175) opened hash-matched JPEG clones in separate 2,056 × 1,290-point windows on the same display. Both began with empty sheets and used the same first 15 file identities in Filename order. The five-column grids used comparable thumbnail widths and independent color calibration. The bounds include the native folder chooser from Open mouse-up through sampled image presentation.

| Folder | App | First sampled thumbnail | All 15 sampled thumbnails |
| ---: | --- | ---: | ---: |
| 2,000 JPEGs | Slug: | 1,196–1,279 ms | 1,196–1,279 ms |
| 2,000 JPEGs | Reference app | 2,034–2,091 ms | 2,142–2,194 ms |
| 10,000 JPEGs | Slug: | 1,443–1,527 ms | 1,527–1,613 ms |
| 10,000 JPEGs | Reference app | 3,028–3,104 ms | 3,104–3,175 ms |

Slug: ran first at 2,000. The reference app ran first at 10,000. These are one scored pair per size with uncontrolled file-cache and background load. Another local preview experiment was active during the 10,000-file Slug: capture. The displayed sample spacing near the milestones was 57–77 ms. This checkpoint covers initial viewport pixels. Preview stepping and scrolling during Ingest stay open in the release comparison. [Traces, build identity, and screenshots](../Build/Benchmarks/matched-viewport-7acf563-2026-11-26/README.md)

### Slug: folder-open stages

Four runs of a separate signed diagnostic build recorded the native Open mouse-up, app timestamps, and the same 24 sampled photo positions. Each run delivered a first batch of 64 captures. Two runs opened 2,000-JPEG clones and two opened 10,000-JPEG clones. The app logs use the same Mach uptime basis as the capture probe and contain a random request ID, process identity, stage, and count.

| Stage | Median | Range |
| --- | ---: | ---: |
| Native mouse-up to picker callback | 242 ms | 176–282 ms |
| Folder authorization and bookmark persistence | 4.7 ms | 3.6–12.9 ms |
| Scan request to first batch on the main actor | 439 ms | 261–690 ms |
| First batch to first image layer assignment | 155 ms | 108–187 ms |
| First batch to 24 image layer assignments | 249 ms | 183–278 ms |

The longest measured app interval starts before the scan task is scheduled and ends when the first batch reaches the main actor. Its total includes scheduling, enumeration, companion grouping, prefix selection, and delivery. In a separate three-run control per folder size, the Release core benchmark delivered the first batch from the same fixture paths in median times of 12.9 ms at 2,000 JPEGs and 55.6 ms at 10,000 JPEGs. The control used a separate process and an uncontrolled OS file cache. The gap identifies the scan and delivery path as the next place to measure, including when the detached worker starts and when it produces its first batch. The WindowServer sample provides the presentation endpoint. [Four correlated traces, core controls, and build identities](../Build/Benchmarks/folder-open-profile-2026-11-24)

### Scan scheduling and first-batch delivery

An additional signed diagnostic build timed the scan consumer entering the main actor, the detached worker starting, and the worker producing its first batch. Four normal-policy runs opened fresh clones of the same fixtures. For each size, one trial deferred accessibility readback until the capture ended and one requested it immediately after clicking Open. Both modes showed a queue wait before the consumer started. The pairs show variable timing across stages, so an isolated readback effect needs more repetitions.

| Normal scheduling stage | Median | Range |
| --- | ---: | ---: |
| Scan request to main-actor consumer | 177.2 ms | 113.5–189.2 ms |
| Consumer entry to detached worker start | 0.04 ms | 0.03–0.08 ms |
| Detached worker start to first 64-capture batch produced | 33.0 ms | 10.8–59.8 ms |
| First batch produced to main-actor receipt | 41.1 ms | 8.4–270.8 ms |

A second build started the worker before scheduling the consumer. In all four corresponding runs the worker started within 0.1 ms of the request and still produced 64 captures first. The bounded stream advanced past that prefix before the consumer handled its first batch. The 2,000-file trials first received 1,024 captures and the 10,000-file trials first received 4,096. Visible thumbnails arrived later in every pair. The conservative lower bound on the delay to all 24 sampled cells ranged from 327 ms to 1,425 ms. The standard release retains the original scheduling with the additional timing markers available by opt-in. [Eight native traces, app timings, and readback receipts](../Build/Benchmarks/scan-delivery-2026-11-24)

## Review-tab updates

An optimized Swift harness compared the previous and updated tab model on the main actor over 160 alternating repetitions per workload. It loaded the same 10,000-JPEG folder twice before timing and confirmed that the scans produced equal capture records in independently allocated arrays. The table uses 50 existing picks and labels. A control with no marks showed similar results.

| Model update | Previous p50 / p95 | Updated p50 / p95 |
| --- | ---: | ---: |
| Apply first 64 captures | 0.043 / 0.054 ms | 0.029 / 0.039 ms |
| Apply a full 10,000-capture folder | 6.36 / 7.67 ms | 4.02 / 4.92 ms |
| Apply 256, 1,024, 4,096, and 10,000 captures in sequence | 9.64 / 11.70 ms | 6.73 / 7.74 ms |
| Apply an independently scanned, unchanged 10,000-capture folder | 34.79 / 40.27 ms | 32.14 / 36.14 ms |

The largest savings came from sharing the scan array with filters off, filling pre-sized indexes directly, and pruning only selected IDs. Lazy tuple sequences took longer to build the indexes in the preliminary test. The timings exclude scanning, decoding, and drawing. The first batch saved about 0.01 ms in median model time. The signed build separately displayed a 10,000-photo grid, applied Picks and reverse order, advanced in Preview, and refreshed the selected preview from an image replaced at the same path. [Harness, timings, and release checks](../Build/Benchmarks/review-projection-2026-11-24)

### Unchanged folder rechecks

An optimized harness ran 14 alternating pairs on 10,000 local JPEG records for each workload. The previous path published four partial batches that a completed tab discarded. It then rebuilt the capture and visible indexes. The updated scanner sends one complete batch on refresh, compares image and companion revisions off the main actor, and preserves the existing tab if the snapshot is equal. Initial opens still deliver a progressive first batch.

| Unchanged recheck | Main-actor apply, previous → updated | Scan plus apply, previous → updated |
| --- | ---: | ---: |
| All photos | 43.71 → 0.002 ms | 240.43 → 204.87 ms |
| Filename filter with 999 matches | 50.68 → 0.002 ms | 253.02 → 207.54 ms |

These medians measure scanning and the model commit. The replacement control changed a paired JPEG while preserving the RAW and capture ID. The updated scanner detected the new revision. The native app refreshed the hidden pin while keeping the candidate in view. [Harness, raw pairs, and app checks](../Build/Benchmarks/completed-rescan-2026-11-24)

### Live folder refresh

Three alternating trials per version used 38,000 synthetic RAW/JPEG pairs on APFS. A writer published 45 more pairs over about 5.3 seconds. Native macOS filesystem notifications drove the production workspace, with no manual refresh. The updated workspace lets the active scan publish and combines requests received during it into one follow-up.

| Median | Previous | Updated |
| --- | ---: | ---: |
| First progressive batch on initial open | 356 ms | 354 ms |
| First new capture after the first arrival | 6.43 s | 1.40 s |
| New captures published while files were still arriving | 0 of 45 | 31 of 45 |
| Last disk arrival to the full updated count | 1.15 s | 1.47 s |

Every run showed all 45 arrivals. These times measure publication to the app model. The signed app separately displayed actual JPEGs as the folder filled, preserved a pinned reference through a verified rename, and displayed the final arrival in Compare. [Harness, raw runs, and native checks](../Build/Benchmarks/live-folder-refresh-2026-11-24)

#### Refresh from file events

The optimized comparison against `9d964a7` added 45 staged RAW/JPEG pairs at 120 ms intervals. Each folder size used three interleaved runs per build. All 18 runs listed every pair and decoded its JPEG thumbnail. Each p95 is the median of the per-run p95 times from disk publication to decode. These measurements cover the production workspace and decoder on internal APFS. [Harness, source checksums, and raw samples](../Build/Benchmarks/targeted-arrival)

| Existing captures | First new JPEG decoded | Per-pair JPEG decode p95 | Last pair listed after the final disk write |
| --- | ---: | ---: | ---: |
| 2,000 | 424 → 466 ms | 556 → 577 ms | 554 → 580 ms |
| 10,000 | 577 → 587 ms | 803 → 768 ms | 342 → 396 ms |
| 38,000 | 1,717 → 1,574 ms | 2,352 → 2,123 ms | 2,149 → 1,932 ms |

Six additional comparisons reread one new RAW/JPEG/XMP capture in the stable 38,000-capture folder. They returned identical ordered snapshots. The median worker time fell from 1,006 to 131 ms. The continuous-arrival timings also include event batching, full-scan fallbacks, and thumbnail decoding. [Stable lookup measurements](../Build/Benchmarks/targeted-arrival/direct-38000.json)

#### Stable targeted name lookup

An optimized comparison against `3af9569` refreshed one or 45 RAW/JPEG groups in stable APFS folders with synthetic ASCII names. The updated lookup skips string conversion for unrelated ASCII entries and reads the recorded spelling of matched members. Each scenario used six alternating trials per build. These medians cover the targeted worker, before watcher delivery, decode, and display.

| Existing captures | Groups refreshed | Median lookup, previous → updated |
| ---: | ---: | ---: |
| 2,000 | 1 | 6.494 → 2.375 ms |
| 2,000 | 45 | 7.552 → 3.905 ms |
| 38,000 | 1 | 117.022 → 38.842 ms |
| 38,000 | 45 | 119.740 → 41.917 ms |

All 48 lookups matched their complete ordered scans. Each member’s URL, path, and revision matched byte for byte, and the two builds produced the same snapshot digest for each fixture. [Harness, source checksums, and raw samples](../Build/Benchmarks/targeted-name-lookup)

## Filename Find

The optimized main-actor harness loaded 10,000 JPEG capture records before timing. It measured the filename projection and its focus and position updates. The first run in each cycle built the folded filename cache. The remaining workloads reused it. The timings exclude directory scanning, image decoding, and display.

| Query | Samples | p50 / p95 |
| --- | ---: | ---: |
| First query, 999 matches | 30 | 17.68 / 19.08 ms |
| Warm query, one match | 120 | 4.15 / 5.00 ms |
| Warm query, zero matches | 120 | 3.63 / 4.17 ms |
| Warm query, all 10,000 matches | 120 | 6.10 / 6.96 ms |
| Warm query, 999 matches | 120 | 4.26 / 5.29 ms |
| Clear the query | 120 | 1.46 / 1.98 ms |

The signed app also exercised keyboard focus and selection in Grid, companion filename matching in Preview, and separate queries in two open folders. [Harness, model timings, and native checks](../Build/Benchmarks/filename-find-2026-11-24)

## Early natural-order prefix

The scanner groups every directory entry before selecting the first 64 image-bearing filename stems. A bounded heap finds that exact natural-order prefix. The rest of the directory continues through the existing sort and publication thresholds. Companion grouping, invalid entries, and ambiguous names are covered by regression cases.

Fifteen optimized alternating pairs compared the previous and revised algorithms on each fixture. All 30 pairs delivered the identical capture order and publication batches. Timings are medians and end inside the app core.

| JPEG files | First capture batch | First decoded thumbnail | 24 thumbnails decoded | Full scan |
| --- | ---: | ---: | ---: | ---: |
| 2,000 | 19.93 → 10.89 ms | 22.85 → 13.96 ms | 52.14 → 42.96 ms | 39.38 → 40.67 ms |
| 10,000 | 91.80 → 49.34 ms | 94.79 → 52.41 ms | 123.74 → 81.71 ms | 189.53 → 191.61 ms |

Peak process memory changed by less than 1 MiB in separate runs. [Probe and raw results](../Build/Benchmarks/exact-prefix-2026-11-24)

## Review during verified ingest

Two Instruments Animation Hitches traces targeted the same signed Slug: process during paired-JPEG stepping and RAW detail. One trace overlapped 20,008 verified copy actions in progress. The control repeated the same sequence after the copies were complete. The comparison uses non-system events for the target PID that started in the first 30 seconds of each trace.

| Slug: workload | Hitch events | Median | p95 | Maximum | At least 50 ms |
| --- | ---: | ---: | ---: | ---: | ---: |
| During ingest | 917 | 20.83 ms | 33.33 ms | 91.67 ms | 6 |
| Without ingest | 918 | 20.83 ms | 29.17 ms | 87.50 ms | 6 |

Long events occurred at roughly five-second intervals in both recordings. All six no-ingest outliers matched GPU driver resource-signpost collection within 15.2 ms. This timing supports a measurement effect. The ingest profile showed the same recording-relative cadence and lacked the matching driver stacks, so attribution there remains uncertain. The fresh 35-second static control produced an incomplete trace bundle. [Original traces](../Build/Benchmarks/gui-soak-2026-11-24/hitches) · [Frame-phase and CPU correlation](../Build/Benchmarks/hitch-phase-2026-11-24)

### Grid page jumps during ingest

Four runs used the same signed Slug: build, 2,056 × 1,290-point window, six-column grid, and 10,000-JPEG fixture at separate cloned paths. Each run started near frame 121 and recorded 14 wheel events of 1,290 points. The actual median interval between events ranged from 304 to 324 ms. The order was idle, ingest, ingest, idle. Both ingest runs copied 10,072 files from a read-only APFS image to the local Data volume. The review folder was foregrounded and the receiving folder stayed open in a background tab.

The probe timestamps native wheel events and samples 192 points in the grid. A settled viewport has two identical complete samples before the next wheel event. The match uses colored sample points that changed from the previous viewport and must hold on consecutive complete samples through the event window. The reported bounds fall between the last unmatched sample and the first persistent match. The underfilled count is the number of complete samples with image-like coverage at least 12 percentage points below the settled reference floor. Gutters and low-chroma image areas affect this coverage measure. The capture gaps describe complete ScreenCaptureKit samples. This workload exercises cold page jumps. Continuous wheel and trackpad scrolling require their own timing.

| Run | Median time to settled samples | Low-coverage samples | p95 capture gap | Files visible around timed sequence |
| --- | ---: | ---: | ---: | ---: |
| Idle A | 125–155 ms | 28/140 | 37.1 ms | |
| Ingest A | 128–159 ms | 32/131 | 38.3 ms | 2,162 to 2,905 |
| Ingest B | 152–187 ms | 39/135 | 38.0 ms | 859 to 1,260 |
| Idle B | 117–145 ms | 29/141 | 35.7 ms | |

All 56 events reached their settled photo samples. Pair B had identical sampled RGB vectors before and after all 14 corresponding jumps. Idle A ended one row deeper than its ingest counterpart and had a different sampled offset, so its latency comparison is descriptive. The complete timed windows in both ingest passes fell inside observed output growth. Independent SHA-256 verification matched all 10,072 names and bytes per run. [Native traces, input receipts, analysis, and copy verification](../Build/Benchmarks/grid-scroll-2026-11-24)

A separate idle Time Profiler pass sampled new rows. In the selected 3.87-second window, decode was the nearest Slug: function in 1,862 worker samples and the scheduler itself in 43. An optimized harness then compared the released two-worker grid with a three-worker candidate across 72 matched cold JPEG pages of 36 thumbnails. Median full-page decode fell from 96.60 to 66.35 ms and p95 from 108.62 to 83.36 ms. Priority Preview p95 went from 25.00 to 25.51 ms when requested with all 36 thumbnails outstanding. First-thumbnail median was 5.43 and 5.54 ms, respectively. The candidate keeps a slot available for Preview. The signed prototype passed the 37 tests that preceded the native follow-up. [Prototype patch, build identities, tests, and core timings](../Build/Benchmarks/grid-scroll-2026-11-24/worker-prototype)

### Native resize and File Size sort during two-destination Ingest

The signed `17a9022` process used the same Contact Sheet window for an idle and active pass through two warm mixed-aspect folders. The 10,000-photo pass used a single native Return from a highlighted File Size menu item. The first three photos matched the predicted byte-count and filename order. Both traces matched the independent pre-command and sorted RGB samples. The 2,000-photo pass tiled the window left through the native Window menu at the same thumbnail size and with the same frame selected. The width changed from 1,380 to 1,028 points in both passes.

| Metric | Idle | During Ingest |
| --- | ---: | ---: |
| Return to settled pixels, 10,000 photos | 665–741 ms | 619–706 ms |
| Visible geometry change to settled pixels, 2,000 photos | 514–642 ms | 646–792 ms |

The drag pilot held the original bounds and its capture stream stopped. The scored tiling pass used frame timestamps for the visible geometry and pixel transitions. The File Size bounds overlap. This single pair per action leaves the latency distribution and the source of the delay open. Sorting was warm because calibration populated its prior result.

Both output counters rose across each measured active interval. The two destinations were distinct APFS volumes on the same Mac's storage. The Log reported 20,144 file actions verified, and the separate receipt for each destination matched 10,072 files and 2,800,514,842 bytes by SHA-256. [Screenshots, raw traces, scorers, and copy receipts](../Build/Benchmarks/native-contact-sheet-2026-11-26/README.md)

#### Timing the menu, sort, and grid separately

A separate Release diagnostic build at `77e8e16` used the same 10,000-photo fixture and selected frame. In two warm idle trials, native Return reached the app's sort handler after 466 and 537 ms. From there, the existing cached-order projection took 9–14 ms, AppKit snapshot preparation and application took 12–14 ms, and the first 10,000-item layout build took about 3 ms. The detached 73–79 ms re-sort ran after the cached order was already submitted. Return to independently matched settled pixels measured 570–635 and 680–741 ms. The time before the handler was the largest measured interval. The trace leaves the cause within that interval unresolved.

One diagnostic 2,000-photo Window → Move & Resize → Left pass changed the window from 1,380 × 880 to 1,028 × 1,290 points. The capture bracketed visible geometry to settled pixels at 480–585 ms using its own final samples. Eight measured row builds totaled 3.9 ms. These are idle diagnostic traces. They leave thumbnail delivery and window animation to be isolated in a separate comparison. [Timeline, raw traces, and diagnostic patch](../Build/Benchmarks/native-sort-profile-2026-11-26/README.md)

#### Native submenu versus direct command

The signed `0040878` diagnostic build mapped grid-focused Return to the same File Size action used by the native submenu. Four warm idle trials ran in one process, with the same 10,000 photos, viewport, selection, and independently calibrated start and end pixels. The order was direct, submenu, submenu, direct.

| Return route | Return to sort handler | Return to settled pixels |
| --- | ---: | ---: |
| Direct from the focused grid | 1–45 ms | 46–99 ms and 96–151 ms |
| From the open Custom Sorts submenu | 449–556 ms | 543–605 ms and 715–773 ms |

The trials isolate the larger delay to the route through the open submenu before the common app handler. They measure key-down through automated native input and leave key release, menu tracking, and the SwiftUI action bridge unresolved. The direct route is a diagnostic. [Native screenshot, paired traces, and scorer](../Build/Benchmarks/native-sort-dispatch-2026-11-26/README.md)

The earlier warm traces also spent 67–80 ms on a redundant detached sort after submitting the cached order. The release code now reuses a complete stock File Size result on the same verified capture revision and locale. A changed revision, a relevant pending write, a forced refresh, or an incomplete result runs the resolver. The regression verifies removal of the redundant worker and keeps the existing projected order and selection. [Workflow tests](../Tests/FrameReviewAppTests/CustomSortWorkflowTests.swift)

#### AppKit tracking with File Size at the top level

A signed `ac83d26` diagnostic build exposed File Size both directly in the Sort menu and under Custom Sorts. Both items called the same handler. The four warm idle trials used one process and window, with the same 10,000 photos, thumbnail size, and selection. Each trial matched independent Filename and File Size pixel samples. AppKit posted menu tracking end, will-send, and did-send notifications in all four trials.

| Return route | Return to end of menu tracking | Return to settled pixels |
| --- | ---: | ---: |
| Top-level item | 440–460 ms | 531–592 ms and 611–665 ms |
| Custom Sorts submenu | 523–586 ms | 628–690 ms and 684–741 ms |

AppKit will-send to the shared handler took at most 0.24 ms. Moving File Size to the top level reduced the observed wait in these trials, but every top-level trial still spent more than 400 ms before menu tracking ended. In all four runs the warm File Size cache avoided launching the detached sort. These traces measure automated Return key-down during a warm idle run. The effect of key release and mouse input remains open. The extra top-level item was limited to the diagnostic build. [Native screenshot and timing evidence](../Build/Benchmarks/native-sort-top-level-2026-11-26/README.md)

### Three grid workers in the signed release

The installed release now allows up to three simultaneous grid ImageIO jobs and four total ImageIO jobs. With three grid jobs active, the fourth slot is available to Preview within the existing memory reservation. Preview-only concurrency stays at three. Speculative work starts only when the grid has no active worker.

The native follow-up restarted signed builds between trials and used fresh clone paths for the same 10,000-JPEG fixture. Each scored comparison matched the sampled RGB vectors before and after all 14 corresponding page jumps. Median wheel spacing in the scored ingest runs was 308–333 ms. All measured ingest intervals fell within verified-copy publication. All five completed 10,072-file copies matched the source manifest by name, byte count, and SHA-256.

| Build and workload | Settled wheel events | Median wheel-to-settled bounds |
| --- | ---: | ---: |
| Two workers, idle | 14/14 | 118–148 ms |
| Three-worker prototype, idle | 14/14 | 104–132 ms |
| Two workers, confirmed ingest repeat | 14/14 | 140–177 ms |
| Three-worker prototype, ingest | 14/14 | 104–139 ms |
| Three-worker release rebuilt from the workspace, ingest | 14/14 | 109–145 ms |

The two three-worker builds had lower median bounds during ingest. For the confirmed two-worker run and rebuilt release, the paired sampling bounds for median reduction span −7 to +67 ms. The sampled results support the worker change with the core decode benchmark. The size of the native gain remains uncertain. One two-worker trace with a 1.875-second input gap and one trace that ended after positioning are archived separately from the scored comparison. The idle candidate trace contained one 852 ms input interval. [Scroll, input, build, and copy receipts](../Build/Benchmarks/grid-workers-live-2026-11-24)

In separate paired-JPEG checks during the prototype comparison, both builds displayed all 40 expected Preview frames in order while files were published. Exact sampled p95 was 128.7 ms for two workers and 124.6 ms for three. The longest sample was 145.7 and 178.5 ms, respectively. Exact and tolerant RGB analysis preserved the p95 ordering. Single passes and roughly 30 ms between complete samples leave the size of any Preview difference uncertain. First-to-last filename publication took 63–79 seconds across the five ingests. That interval covers different foreground actions across the runs. [Preview and activity verification](../Build/Benchmarks/grid-workers-live-2026-11-24/preview-overlap.json)

### Fractional wheel pilot

Both apps opened local APFS clones of the same 10,000-JPEG folder at their existing thumbnail sizes. Each received 24 fractional wheel actions. The process-scoped observer saw exactly 24 events per app with the same −297 point delta and no gesture phase or momentum.

| App | Median native input interval | Native interval range | First reported photo after the sequence |
| --- | ---: | ---: | --- |
| Slug: | 151 ms | 96–385 ms | `Frame_000209.jpg` |
| Reference app | 210 ms | 127–376 ms | `Frame_000856.jpg` |

Both began at `Frame_000001.jpg`. Slug: exposed viewport filenames through accessibility. In the reference app, selecting the upper-left tile after the capture gave the final filename. The pilot established that equal wheel deltas can move through different numbers of photos. A continuous-motion comparison still needs matched layout, actual travel, and input cadence. The WindowServer samples describe capture cadence and sampled image coverage. [Raw traces, scorer, and synthetic checks](../Build/Benchmarks/wheel-pilot-2026-11-24)

### Tile update cost and wheel cadence

The diffable data source and display delegate configured the same entering tile. The app now skips identical filename, badge, accessibility, and layer updates while still checking for a changed image request or folder lease. In an optimized offscreen replay, the 48 visible tiles performed 48 decoration passes at first layout instead of 144. Thirty 30-point scroll steps performed 40 instead of 80. In a separate warm-cache timing, the median update over 48 unchanged tiles took 0.049 ms, down from 0.321 ms. A pass that moved one selected, picked, and rated tile took 0.065 ms, down from 0.332 ms. These timings measure application CPU work with decoded images already in memory.

In the signed apps, 24 serial wheel actions with no deliberate pauses landed at median intervals of 170 ms in Slug: and 174 ms in the reference app. Both received the same −77-point events. Their scrollbar fractions advanced 3.91% and 11.20%, respectively, with different tile layouts. A third trial sent events to the Slug: process while both windows were open and observed no grid motion. These traces characterize the input tool and the successful wheel bursts. A continuous comparison requires a sustained gesture with comparable travel. [Probe, native traces, and build verification](../Build/Benchmarks/tile-presentation-2026-11-25)

### Scrollbar drag feasibility

A process-scoped observer measured two automated native scrollbar drags in a 2,000-photo sheet in the reference app. Dragging 30 and 90 points moved the scroll position to 2.59% and then 10.36%. Each sequence delivered three drag events. Native event timestamps spanned 0.263 and 0.393 ms, while the listener saw the callbacks over 29.7 and 38.4 ms. The window stream recorded one complete sample during each callback span. The tool exposes endpoint positions, so sustained-motion timing remains open. [Raw traces and validator](../Build/Benchmarks/scrollbar-pilot-2026-11-24)

### Reference app comparison during ingest

Both apps copied 10,000 generated JPEGs and 72 copies of a public Sony ARW from the same mounted APFS disk image to separate empty folders on the local Data volume. Rename and backup were disabled. Both reviewed the same separate 48-pair fixture in 2,056 × 1,290-point windows. Slug: kept its destination open in a background tab. The reference app’s automatic destination contact sheet was disabled for the run. Each output independently matched all 10,072 source names, sizes, and SHA-256 hashes, totaling 2,800,514,842 bytes.

The timed runs used 40 Right events and the same sampled photo region as the idle pilot. A directory observer bracketed a span of growing output counts on the same monotonic clock. All measured key-to-visible-frame intervals were inside each app’s observed growth window. The observer ended at 10,013 entries in the reference app’s timed run. Subsequent independent checks verified all 10,072 files. This method establishes that review overlapped file publication. Copy throughput and time to verified completion were outside the measurement.

| Run and analysis | Frames matched | Median | p95 | Appeared after following key |
| --- | ---: | ---: | ---: | ---: |
| Reference app, exact RGB | 40/40 | 216.2 ms | 342.8 ms | 11 |
| Slug:, exact RGB | 14/40 | 138.5 ms | 188.0 ms | 3 |
| Slug:, RGB tolerance check | 40/40 | 129.1 ms | 171.2 ms | 10 |

Slug:’s remaining photo matches were within 2.24 Euclidean RGB units of the calibration. The tolerance check allowed up to 3 units and changed none of the four idle controls or the reference result. It also left 22 samples of Slug:’s dark viewer background unclassified. Complete window samples arrived at median intervals of 42.5 ms in Slug: and 37.6 ms in the reference app. A 2.55-second gap and a 33 ms burst in Slug:’s actual key stream differed from the reference app’s cadence. The controlled repeat below used a minimum inter-key interval and alternating app order. [Pilot traces, calibration, hashes, analysis, and build IDs](../Build/Benchmarks/ingest-comparison-2026-11-24)

#### Controlled paired-preview repeat during ingest

The installed three-worker Slug: release and the Camera Bits reference app (2026.6 build 9175) used four fresh clones of the same 48-capture RAW+JPEG fixture. Both showed 1,800 × 1,200 companion JPEGs in 2,056 × 1,290-point windows. Each run started at frame 1 and stepped through 40 frames in filename order. Both apps copied the same 10,072 files from one read-only APFS image into a fresh local Data volume folder. Slug: kept the receiving folder open in the background. The reference app’s automatic destination sheet was disabled for the tests.

| Pair and order | Slug: median / p95 | Reference app median / p95 | Reduction in sampled p95 |
| --- | ---: | ---: | ---: |
| A, Slug: first | 93.6 / 123.7 ms | 129.9 / 210.9 ms | 41.3% |
| B, reference app first | 105.9 / 139.0 ms | 133.2 / 191.9 ms | 27.6% |

All four scored trials matched all 40 images in order using exact RGB against their app-specific calibration. Median native key spacing was 312–317 ms, and all accepted intervals lasted at least 265 ms. A recorder that ended before the reference app’s key sequence and a pass in the reference app with one 254 ms key interval are archived as excluded trials. Complete window samples arrived at median intervals of 30–37 ms. Allowing a radius of three RGB units retained the p95 ordering in both pairs.

In each scored trial, every interval from a native key event to its displayed photo fell within the independently observed period of increasing destination filenames. Each scored destination matched all 10,072 expected names, sizes, and SHA-256 hashes, totaling 2,800,514,842 bytes. The p95 results apply to fit review of this paired-JPEG fixture. Viewer chrome, color rendering, system caches, and the sampling intervals affect the comparison. [Runs, calibration check, copy receipts, and settings restoration](../Build/Benchmarks/active-copy-ab-2026-11-24)

### Cold RAW Detail with an embedded draft

RAW Detail now asks for an embedded camera thumbnail when the current standalone RAW has neither a retained image nor a matching cached preview. The draft uses ImageIO and can appear while Core Image renders the full RAW. The thumbnail request has no RAW-render fallback. A decoded detail image takes precedence as soon as it arrives.

In 24 optimized engine trials on public Sony ARW, Nikon NEF, Canon CR3, and Ricoh DNG fixtures, the four camera medians for the first image ranged from 261–504 ms with the full render alone and 24–47 ms with the concurrent draft. Median full-render time changed by −23 to +21 ms across cameras. In a separate signed Compare check, the first sampled image after a fresh, filtered-out Nikon reference left the screen arrived in 36 ms with the draft, down from 257 ms with the old build. The candidate's full render took 287 ms from that same milestone. Both builds settled to the same sampled full RAW pixels. [Native traces, benchmark source, and test logs](../Build/Benchmarks/cold-raw-detail-2026-11-25)

### Preview prefetch during transfer

Two signed Slug: builds alternated over four runs. The baseline deferred fit prefetch while a transfer was active. The prototype prefetched the next capture when its fit representation resolved to a JPEG or another raster format. Each run used a fresh review folder path with the same 48 pairs and a fresh destination for the same 3,512-file ingest from a separate APFS image. The input driver aimed for at least 265 ms between Right presses and never compressed later input to catch up. The actual median interval was 266–269 ms across runs.

Each run matched all 40 expected images exactly, with zero complete samples of the dark background at the 12 measured points. The observer showed growth throughout all timed advances. All 3,512 files per run matched the independent SHA-256 manifest. The table uses exact image matching. The archived RGB tolerance check covers all 40 steps per run as well.

| Run | Preview median | Preview p95 | First file to all filenames visible |
| --- | ---: | ---: | ---: |
| Baseline A | 85.7 ms | 114.8 ms | 25.63 s |
| Prefetch A | 102.0 ms | 119.4 ms | 26.75 s |
| Baseline B | 85.3 ms | 116.3 ms | 27.13 s |
| Prefetch B | 88.7 ms | 114.6 ms | 25.63 s |

The baseline already displayed each expected preview without a sampled gap in these runs. The candidate gave no observed continuity benefit, and its median latency was higher in both pairs. The source and signed release were restored to the baseline. The larger earlier workload and its uneven input remain relevant to reproducing the original gaps. Filename publication time excludes work after the last name appeared. [Four runs, signed build IDs, and independent verification](../Build/Benchmarks/preview-continuity-2026-11-24)

### Transfer readiness calculation

An optimized Swift harness evaluated the original `FileJob.copyDestinations` getter and the production transfer index on 10,000 synthetic capture groups and 24,000 in-memory primary and backup receipts. The index normalizes destination identities once per run, records each group’s identities, and determines readiness from the job’s current receipt statuses. Each tested state returned exactly the same reservations and primary-ready flag, including mixed-stem groups, case and Unicode aliases across groups, and pending or failed companions.

| Status snapshot | Original median | Indexed median |
| --- | ---: | ---: |
| All items pending | 74.0 ms | 10.4 ms |
| Mid-copy | 38.3 ms | 5.2 ms |
| Primary complete, backup partly offline | 19.4 ms | 2.6 ms |
| 99 backup capture IDs pending | 1.15 ms | 0.08 ms |
| All items complete | 0.08 ms | 0.02 ms |

Building the index and computing its first snapshot took 82.1 ms at the median. Later reports use the index and read statuses directly. The benchmark measures synchronous calculation only. The signed app now consumes the indexed snapshots through one ordered stream. It discards queued intermediate snapshots when rendering falls behind and consumes the final published snapshot before ending the transfer. [Optimized harnesses and timing output](../Build/Benchmarks/copy-readiness-2026-11-24)

### Destination capture-name checks

Four optimized runs alternated the previous and updated core on local APFS. Each trial copied the same 2,000 generated JPEGs to a fresh destination. Each output independently matched the source by name, length, and SHA-256. The source manifest matched after the trials.

| Workload | Previous median | Updated median |
| --- | ---: | ---: |
| Warm plan for 10,000 JPEGs | 341.0 ms | 390.4 ms |
| Transfer start to first verified primary capture, 2,000 JPEGs | 48.1 ms | 54.1 ms |
| Full verified transfer, 2,000 JPEGs | 11.89 s | 13.48 s |

The first measurement uses 12 warm observations per variant. The remaining medians use two transfers per variant. The full transfer took about 13% longer in these trials. The first-capture clock stops at journal-backed readiness, before the window displays decoded pixels. The planner reads each destination once. Publication does bounded, descriptor-relative companion lookups around the existing exclusive rename, and recovery rechecks identity before accepting an already published file. [Harness, exact-source hashes, and receipts](../Build/Benchmarks/capture-collisions-2026-11-24)

#### Recovery follow-up

Four fresh runs compared the first collision-check implementation with the reviewed update. The update avoids duplicate rename preflight probes, prepares each filename prefix once, and adds size and modification-time checks for job-owned companions. All 8,000 destination hashes independently matched. Each version also completed 12 warm plan observations for the 10,000-file folder.

| Workload | First collision checks | Reviewed update |
| --- | ---: | ---: |
| Warm 10,000-JPEG plan, median | 352.93 ms | 352.59 ms |
| First verified primary capture, median | 58.16 ms | 54.22 ms |
| Full verified 2,000-JPEG transfer, two runs | 12.04 s and 12.82 s | 12.52 s and 10.82 s |

Each matched pair favored a different version for first-capture and total time. The timing data therefore leaves the performance gain unproven. [Exact-source receipts](../Build/Benchmarks/capture-recovery-followup-2026-11-24)

## One-hour GUI soak

The signed build ran for 3,600.51 seconds in the same process and window. The sampler recorded 242 heartbeats and 7,145 image samples with zero stream errors. Live checks included a two-volume ingest with 20,008 verified actions, scrolling and previews during ingest, RAW detail and the corrupt-RAW fallback, pinned comparison, and backup loss and recovery. Sixteen additional keyboard and grid checks ran from minute 20 to minute 50. The final comparison still displayed the expected reference and candidate at minute 59.

Sampled resident memory peaked at 601 MiB. Sampled physical footprint started at 1,188 MiB, peaked at 1,260 MiB, and ended at 1,187 MiB in the already-used process. The passive stream sampled window content and process resources. The interaction checkpoints provide the evidence that review remained responsive. [Soak summary, binary fingerprint, and raw evidence](../Build/Benchmarks/gui-soak-2026-11-24)

After the hour, the updated signed build reopened the same journal and resumed the four unfinished backup files left deliberately pending. The original primary files and receipts stayed byte-for-byte identical. That build also opened a fresh 10,000-file fixture and displayed the correct first preview and neighbor. The sustained capture’s binary fingerprint and the updated build’s fingerprint are recorded separately. [Restart and resume receipts](../Build/Benchmarks/gui-soak-2026-11-24/restart-phases.jsonl)

## Expanded Ingest planning

Six alternating Release observations per variant previewed 10,000 generated JPEGs. The nested case distributed the files across eight output folders. The plans created no directories or files. Keeping the existing file and companion checks, the optimized planner reused the capture order within each output folder and avoided redundant work for captures with one image.

| Workload | Initial median | Optimized median |
| --- | ---: | ---: |
| Legacy flat plan, measured in each run | 439 ms | 370 ms |
| Expanded flat plan | 805 ms | 594 ms |
| Expanded nested plan | 1,046 ms | 668 ms |

These timings cover preview planning. Copy throughput and photo presentation have separate measurements earlier in this document. The legacy measurements show the difference in baseline timing between the two runs. [Raw timings](../Build/Benchmarks/expanded-ingest-planner-2026-11-25)

## Incremental transfer progress

The signed app updates the footer and Transfer History with counts and changed file statuses. It releases a capture when every associated group at that destination verifies. A separate signal opens the first verified primary folder, and the journal supplies the final state after Stop.

The isolated Release benchmark replayed 2,000 status changes with 65 progress callbacks. Across 15 passes per variant, median reporting time fell from 35.62 to 8.30 ms. Nine whole transfers varied reporting implementations and launch order. Each copied 2,000 generated JPEG and XMP files on APFS, and every independently recomputed source, output, and journal hash matched. Median first verified primary stayed near 65 ms. Whole-transfer medians were 12.28 s for the previous reporter and 10.59 s for the incremental reporter, with overlapping ranges. [Methods, raw data, and reproduction script](../Build/Benchmarks/transfer-progress-deltas-2026-11-25/README.md)

## Transfer History reads

Seven warm passes alternated read order against one synthetic APFS journal with 65 jobs and 24,577 items. One unfinished job contained 384 items. The benchmark compared all three APIs in the same Release build and checked that the summaries and unfinished jobs agreed with full history. [Raw runs](../Build/Benchmarks/transfer-history-summaries-2026-11-26/raw.json) · [Source hash](../Build/Benchmarks/transfer-history-summaries-2026-11-26/source.sha256)

| Journal read | Median |
| --- | ---: |
| Load all jobs and their files | 605.24 ms |
| Load sidebar summaries on the read-only connection | 0.52 ms |
| Load unfinished jobs for recovery | 10.57 ms |

These timings cover warm journal reads. First-time migration, status writes, and window rendering have separate costs. Run `Build/Benchmarks/transfer-history-summaries-2026-11-26/run.sh` from the repository to build the harness, generate a disposable journal, and print the result JSON. [Reproduction script](../Build/Benchmarks/transfer-history-summaries-2026-11-26/run.sh)

## Rename setup

Seven alternating warm runs used 5,000 disposable paired captures in the Debug application model. The current Rename command published its draft in a median of 14.87 ms. A replay of the former setup body, which discovered companions before showing the draft, took 152.69 ms. One asynchronous Review Plan run took 933.99 ms and produced 10,002 actions. The first and last NEF, JPEG, and XMP names matched the expected case. All original names, bytes, and file revisions matched afterward, and the transfer journal contained no new jobs. The measurement ends at model publication and does not include native window paint. [Benchmark, raw runs, and reproduction](../Build/Benchmarks/rename-setup-model-2026-11-26/README.md)
