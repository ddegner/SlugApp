# Desktop qualification

Run from the repository root on macOS with the supported Xcode selected. Use disposable photo folders and the separate UI test host. Never point caption or soak tools at a photographer's originals.

## Automated checks

Build and run the macOS `FrameReviewUITests` scheme in Release, with parallel UI testing disabled. Each fixture creates photographs, a folder tree, defaults, and support data independently. If macOS displays “XCTest is trying to Enable UI Automation,” approve the request in that dialog using the Mac login password or the authentication option shown. An automation setup timeout happens before any test case starts. Use `xcrun xcresulttool get test-results tests --path RESULT.xcresult` to distinguish a runner failure from a failed test assertion.

`run-model-tests.py OUTPUT` builds/discovers tests, runs pure models concurrently, then runs workflow and native suites serially in fresh processes. It bounds each test process and records every result. The fresh-process boundary avoids sharing NSApplication, responders, and native window state between suites. `--skip-build` reuses a build whose sources have already been verified.

The timed filmstrip UI test explicitly skips when its runner cannot inject events. In that case run the trusted standalone `FilmstripProbe.swift`. Skipping event injection is not a passing timing trial.

Run `bash tools/qualification/test-application-export.sh` to exercise Open in Application with a temporary local receiver and three generated JPEGs. The test sends arrow keys and Return to the export picker, checks that the window closes for each mode, verifies file order and sidecar locations, and undoes the move. The receiver reads only test JPEGs. This requires a logged-in Mac desktop.

## Standalone tools

Compile each Swift tool with `swiftc -O -parse-as-library`, then run its executable with the arguments below. Native input needs Accessibility permission; pixel capture also needs Screen Recording permission.

| Tool | Arguments | Evidence |
| --- | --- | --- |
| `MakePhotoFixtures.swift` | `FOLDER COUNT` | Fixed 1800×1200 JPEGs; 128 distinct patterns; first 41 are distinct |
| `PresentationBenchmark.swift` | `APP FIXTURES OUTPUT` | Event times, captured pixels, settled templates, memory samples, capture cadence |
| `FirstViewportBenchmark.swift` | `APP FIXTURES OUTPUT` | Folder-open to first-photo visible pixels; starts capture before opening the folder |
| `CaptionBenchmark.swift` | `APP DISPOSABLE_FIXTURES OUTPUT` | Save & Next latency and retained editor focus |
| `NavigationRepeatProbe.swift` | `UI_HOST FIXTURES OUTPUT [compare]` | Independently recorded delivered events and final eligible target in both directions |
| `FilmstripProbe.swift` | `APP FIXTURES OUTPUT [bottom|left] [compare]` | Click then Right at 50, 200, and 700 ms; observation beyond the double-click interval |
| `FolderDrawerProbe.swift` | `APP FIXTURES OUTPUT` | Native wheel input around the top of the Contact Sheet |
| `ReviewSoak.swift` | `UI_HOST DISPOSABLE_FIXTURES OUTPUT ACTIVE_SECONDS` | Exact caption readback, focus retention, delivered navigation events, Compare at 100% |

The UI host records delivered input as newline-delimited JSON when `FRAME_REVIEW_UI_INPUT_LOG` points inside an authorized disposable folder. Readers also accept older array receipts. Receipt recording is disabled during performance runs. Tracing is enabled only for separate diagnostic runs by setting `FRAME_REVIEW_TRACE=YES`.

Use a fresh disposable copy per caption run. The caption benchmark selects the first tile through Accessibility, requests sidecar mode from the UI host, and sends keys to its PID. It measures until the next title, empty focused text area and exact caption on disk all agree. A second read verifies all three after the timer stops. This measures observed readiness, including Accessibility response time.

For diagnosis, set `FRAME_REVIEW_TRACE=YES` on the caption benchmark and capture the `ReviewTrace` category in the `com.degner.framereview` subsystem. Match each row's `issuedNS` to the following `metadata_save_shortcut` and group events by interaction ID. Compare the start and end of each metadata read, write plan and sidecar application with navigation, resumption on the main actor, the focus request and history completion. A focus request can precede native focus. Draft checkpoints run independently. Use untraced pairs for the actual speed comparison.

The presentation and repeat tools send held arrows through the foreground event stream because direct PID delivery can lose autorepeats. Keep the isolated host frontmost. A foreground change during a hold cancels the trial.

A repeat trial is valid only when the application independently recorded all 20 key-down events. Incomplete delivery is an invalid trial. The presentation benchmark's intermediate repeat frames do not establish event delivery or require every obsolete frame to be painted; use the repeat probe to qualify the final eligible target.

The soak pauses when another application becomes foreground, and paused time does not count toward its active duration. Its key events target only the isolated application PID. Use at least 64 fixture photos.

## Performance protocol

Preserve the reviewed Release binary and record binary/source identities. Give baseline copies fresh application identities so saved sessions and caches do not change startup conditions. The UI host supplies fresh defaults and support storage automatically.

Use the same 2,000- and 10,000-photo fixtures, viewport dimensions, Details visibility, and filmstrip position. Alternate baseline/candidate order for at least three matched pairs per fixture. Keep builds, tests, instrumentation, and unrelated desktop input out of measured runs. Store raw samples, including unsuccessful trials.

`summarize-presentation.py INPUT... --output OUTPUT` matches each event to the first captured frame whose pixels change to its independently settled target template. Calibration images must be distinct. The scorer excludes the reverse calibration walk, rejects ties, and reports missing targets, nearly uniform blank frames on the patterned fixtures, lost matches, and actual frame-capture gaps. The requested 120 Hz capture rate can exceed the observed cadence.

The completion gate is a repeatable 20% improvement in warm-preview p95, with first viewport, caption latency, and peak memory within 5% or demonstrated measurement uncertainty. A 50 ms warm-preview p95 remains the longer-term target. Keep decode, submission, display-link acknowledgment, and observed pixels separate.

A qualification report must explicitly identify missing authorized camera RAW/JPEG fixtures, incomplete input delivery, unperformed ingest verification, or a soak shorter than the requested duration.
