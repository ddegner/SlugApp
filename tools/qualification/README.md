# Desktop qualification

Run from the repository root on macOS with the supported Xcode selected. Use disposable photo folders and the separate UI test host. Never point caption or soak tools at a photographer's originals.

## Slug Server

Test the [host CLI](../slug-server/README.md#prepare-one-share) on an ordinary Mac or Linux account with OpenSSH client and server tools. Use the same steps on APFS and Linux ext4 or Btrfs. Set `SLUG_TEST_ROOT` and `TMPDIR` to a private disposable directory on the test volume. Choose an unused `release` directory inside it.

The [test client](../slug-server/test-client.py) builds the worker command and reads length-prefixed replies across the process, SSH and shared-archive checks. Use `checked` when a refusal should fail the test, `request` to inspect a refusal and `emit` to interrupt a command before reading its reply.

Follow the [host build and signing instructions](../../docs/development.md#build-and-sign-a-server-release). Use a disposable SSH signer and an isolated account for Linux test builds. Never replace an operator’s trust file. For a Mac development check use the Developer ID Application identity and `SLUG_TIMESTAMP=none` only for local disposable artifacts.

~~~sh
tools/slug-server/build.sh "$SLUG_TEST_ROOT/release"
python3 -IB tools/qualification/slug-ssh-check.py "$SLUG_TEST_ROOT/release"
~~~

On macOS, run `python3 -IB tools/qualification/slug-remount-check.py "$SLUG_TEST_ROOT/release"`. The test creates two temporary APFS images and requires the photo disk’s device number to change. It reopens the saved installation, restores a trashed JPEG and undoes a caption. Never substitute a real photo volume.

On Linux, set `SLUG_TEST_ROOT` to a private test directory on ext4 and repeat on Btrfs. Run `python3 -IB tools/slug-server/check-shared-archive.py "$(cat "$SLUG_TEST_ROOT/release/image-id")" "$SAMPLE_JPEG"` with the acl tools and rootless Podman. The test maps two subordinate IDs, checks prior-owner access, masked ACLs, user attributes and Undo. The worker running alone must refuse an unmapped ACL and name the affected file. Run the [installation check](#matched-server-releases) with `--admin` to exercise the host and worker together. Tagging a RAW must preserve the exact access lists on the paired JPEG and existing XMP, including named users and groups outside the worker’s ID map. Undo must restore the original bytes and retain those permissions. Compare `--folder-id` for two Btrfs subvolumes with equal root inode numbers. Their IDs must differ.

The [SSH test](slug-ssh-check.py) starts its own loopback-only sshd on an ephemeral port. Repeat with `--ipv6` to verify IPv6 host pinning on a custom port. OpenSSH checks every parent of its authorization file, so the test creates a temporary owner-only folder under the account’s home. Set `SLUG_SSH_HOME` to that real home if the runner overrides `HOME`. The test uses generated host and client keys. It leaves system SSH settings and the user’s keys alone. It checks repeat setup, command restrictions, simultaneous sessions, name revocation, signature rejection, failed activation with rollback, updates, captions, Undo, transfer, Rename, Trash, Restore and offline unshare. The test removes its own fixtures and keys on exit. Remove the disposable build directory and any new unused test image after the run. Keep any image already used by another installation.

See [worker qualification](#worker-qualification) for the camera suite and the pinned Linux build. The optional independent metadata comparison uses ExifTool only on copies of the four public fixtures. Supply an absolute path to the ExifTool executable. Run with a current Mac toolchain from the repository root.

```sh
(
    set -eu
    run="$(mktemp -d /private/tmp/Slug-Metadata.XXXXXXXX)"
    trap 'rm -rf "$run"' EXIT
    export TMPDIR="$run/" SLUG_TEST_ROOT="$run"
    python3 -IB tools/qualification/slug-camera-fixtures.py "$run/cameras"
    tools/with-build-lock swift build --scratch-path "$run/Build" --product slug-server-worker
    python3 -IB tools/qualification/slug-metadata-compare.py "$run/Build/debug/slug-server-worker" \
        "$(command -v exiftool)" "$run/cameras"
)
```

The [wire smoke test](slug-wire-smoke.py) takes the worker path and a test JPEG. It checks Photo Info for a JPEG and a damaged neighbor, observes an arrival, an in-place change and a removal, drops a reply, reopens the worker, checks Undo and compares two downloads. It also drops a Batch Template reply between two photos, checks the saved sequence in a fresh worker and undoes the verified edit. For the optional companion interruption check, pass the pinned `04_Sony.ARW` as the third argument. It creates a private copy and terminates its own worker between the XMP and RAW writes. The saved sidecar must be reversible while the RAW bytes stay unchanged. The probe then checks the primary RAW clock and dimensions and compares the paired JPEG with the standalone JPEG. A missed interruption window is inconclusive. Run again in a quiet environment. Keep `TMPDIR` and `SLUG_TEST_ROOT` in the disposable run directory on the test volume.

To measure monitoring separately, run `python3 -IB tools/qualification/slug-server-metrics.py --watch "$worker" "$small_jpeg"` with the same disposable directory settings. Use a small JPEG, since the script makes 2,000 copies. Run with builds and other tests idle for timing comparisons. It reports the median time and reply payload size for a full listing, idle checks, one arrival, a focused in-place edit and a removal. Without `--watch`, it measures 12 pairs using `FRAME_REVIEW_TEST_SONY_ARW` and the JPEG.

## Worker qualification

Use a temporary run directory on the test filesystem. Run [the pinned fixture fetcher](slug-camera-fixtures.py) with a new output directory under that run. Use the four [camera environment variables](#automated-checks) for the Sony, Ricoh, Canon and Nikon files. Set both `TMPDIR` and `SLUG_TEST_ROOT` to the same private writable directory on the test filesystem. Podman’s default temporary directory may be on a different filesystem. Run `/usr/local/bin/slug-tests` inside the builder image with network disabled, fixtures mounted read-only and the run directory mounted read-write. On a Mac, use `tools/qualification/run-tests.sh --filter SlugWorkerTests`. A skipped camera test leaves qualification incomplete.

For Sony HIF plus ARW, use read-only copies in the disposable directory. Include both ILCE-7RM5 resolutions and both portrait rotations. Compare embedded previews at 384, 512 and 1,280 pixels and a 2,048-pixel primary on both Mac paths. Verify orientation and registration against the full image at the displayed resolution. Check color against the full-range HEVC signal after conversion to sRGB. A synthetic portrait with an unreadable primary and RAW isolates thumbnail decoding. Time the first tile, 12-tile grid, browsing Fit and settled Fit with fresh app caches, alternating builds on the same groups. Confirm stale revisions fail and the originals remain unchanged.

Check the clock, lens and dimensions against the corresponding originals. The Nikon Z 6 sample should report 6048 × 4024, the Sony and Ricoh samples 6000 × 4000 and the Canon sample 6720 × 4480. For a Fujifilm RAF, compare the RAW dimensions with the smaller embedded JPEG. The worker reads Nikon’s CropArea and Fujifilm’s RawImageCroppedSize when present. [ExifTool’s Nikon definitions](https://github.com/exiftool/exiftool/blob/master/lib/Image/ExifTool/Nikon.pm#L2129-L2134) and [Fujifilm definitions](https://github.com/exiftool/exiftool/blob/master/lib/Image/ExifTool/FujiFilm.pm#L1306-L1319) document the field order.

Check folder containment, stale files, all seven destinations, competing sessions, interrupted replies and Undo. Check cold and warm browsing, select A and B, inspect and rate C, download the selection and undo the rating. Verify the bytes in the copied files. Remove disposable test inputs and builds on both success and failure.

With `SLUG_TEST_ROOT` set to the temporary directory, run `python3 -IB tools/slug-server/check-writer.py WORKER`. Supply the built executable path on the Mac or the pinned local Podman image ID on Linux. The check keeps the writer’s input pipe open with no traffic for one minute. A second session must remain read-only until the writer exits, then gain write access on the same connection. A third session that only pings must stay read-only.

## Automated checks

The [local build lock](../../docs/development.md#build-and-test) queues compiler commands across Mac runners. Run `python3 -IB tools/qualification/test-build-lock.py` to check contention and recovery with disposable stand-ins for the compilers.

Run `tools/qualification/run-tests.sh` for the Swift suite. The runner removes its temporary build and test data on exit, including after a failed test. The test process also cleans up its own fixture and preference files when launched directly.

Run `tools/qualification/run-ui-tests.sh` for the macOS `SlugAppUITests` scheme. It runs Release tests serially from a temporary copy of the current source, including local edits. This keeps the runner outside Documents when the checkout lives there. The script discards its copy, build, session data and Xcode result bundle on exit. To keep the results, set `SLUG_UI_RESULT_BUNDLE` to a new absolute path or a path relative to the repository root, such as `Build/Review.xcresult`. Each fixture creates photographs, a folder tree, defaults, and support data independently.

To check just the toolbar filters, run

```sh
tools/qualification/run-ui-tests.sh \
  -only-testing:FrameReviewUITests/PhotoContextMenuUITests/testToolbarFilterClicksToggleIsolateAndRestore \
  -only-testing:FrameReviewUITests/PhotoContextMenuUITests/testFilterMenusUseTheClickedStarAndSwatch
```

The Finder tests drag a disposable text file into an open Contact Sheet, verify both paths and Undo, and close only the Finder window opened for that fixture. Set `TEST_RUNNER_FRAME_REVIEW_TEST_BACKUP_VOLUME` to the root of a writable disposable second volume for the cross-volume and Command-drag cases.

If macOS displays “XCTest is trying to Enable UI Automation,” approve the request in that dialog using the Mac login password or the authentication option shown. An automation setup timeout happens before any test case starts. Use `xcrun xcresulttool get test-results tests --path RESULT.xcresult` to distinguish a runner failure from a failed test assertion.

`run-model-tests.py OUTPUT` builds and discovers tests, runs pure models concurrently, then runs workflow and native suites serially in fresh processes. It bounds each test process and records every result. The fresh-process boundary avoids sharing NSApplication, responders, and native window state between suites. Only the requested `OUTPUT` reports remain. `--skip-build` reuses an existing SwiftPM build in the checkout and leaves it in place.

Use `--serial-models` for repeatable deadline checks. Keep compilers, other UI tests and bulk file operations idle during timing and folder-watch checks. Test discovery must assign every test to exactly one group. A group that executes zero tests fails the run.

For metadata qualification, export absolute paths to disposable copies of compatible camera originals in `FRAME_REVIEW_TEST_SONY_ARW`, `FRAME_REVIEW_TEST_DNG`, `FRAME_REVIEW_TEST_CANON_RAW_EOS_R` and `FRAME_REVIEW_TEST_NIKON_NEF`. Then run the following commands.

```sh
python3 tools/qualification/run-model-tests.py Build/Qualification --serial-models --require-cameras
python3 tools/qualification/check-camera-tests.py Build/Qualification/pure-models.log Build/Qualification/ServerSessionTests.log
```

The second command repeats the [required camera checks](required-camera-tests.json) independently. Ordinary development runs can skip absent camera fixtures. Keep second-volume tests and optional additional camera models separate from the four required samples. Run the [save-mode matrix](../../docs/jpeg-raw-compatibility.md#save-mode-matrix) to check target selection and actual file contents.

The timed filmstrip UI test explicitly skips when its runner cannot inject events. In that case run the trusted standalone `FilmstripProbe.swift`. Skipping event injection is not a passing timing trial.

Run `bash tools/qualification/test-application-export.sh` to exercise Open in Application with a temporary local receiver and three generated JPEGs. The test sends arrow keys and Return to the export picker, checks that the window closes for each mode, verifies file order and sidecar locations, and undoes the move. The receiver reads only test JPEGs. This requires a logged-in Mac desktop.

## Two-card assignment

Build the Release UI test host with Xcode. From the repository root, set `DD` to the build’s DerivedData folder, `FIXTURES` to the generated 2,000-photo folder and `RUN` to a new directory that does not yet exist. Link the tool with the same Release objects as the host. For an Apple silicon Mac, run

```sh
products="$DD/Build/Products/Release"
swiftc -target arm64-apple-macosx27.0 -parse-as-library -O -I "$products" \
  -Xcc -fmodule-map-file="$DD/Build/Intermediates.noindex/GeneratedModuleMaps/CAdobeXMP.modulemap" \
  tools/qualification/AssignmentBenchmark.swift "$products/FrameReviewCore.o" \
  "$products/FrameReviewMetadata.o" "$products/CAdobeXMP.o" \
  -lc++ -lexpat -lsqlite3 -o "$DD/AssignmentBenchmark"
"$DD/AssignmentBenchmark" "$FIXTURES" "$RUN"
```

The tool copies 750 generated images to each simulated card, runs Ingest, selects every 25th photo, assigns ratings and captions, and corrects one caption. It measures the first verified capture released to the app separately from completion of all 1,500. This is a worker measurement. Observe the first usable frame separately in the desktop UI.

The tool verifies 60 delivered image and sidecar pairs, then injects a disk-full failure before pair 31 at a fresh destination. It reopens the journal and checks the published files, captions, ratings and source bytes. A failed guard exits the tool. Keep the output directory for inspection.

### Working through an assignment during Ingest

[SimulatedAssignmentTests](../../Tests/FrameReviewAppTests/SimulatedAssignmentTests.swift) drives the app's workspace with two cards of 750 distinct JPEGs, a working folder, a separate backup volume and a local receiving extension. It rates and captions 60 selects as photos arrive, corrects a caption immediately before Rename, changes the selection for Undo and Redo, and corrects another caption just before exporting JPEGs. A second export loses the acknowledgment for photo 31. After quit preparation a fresh workspace inspects interrupted exports and recovers transfer reports. It checks that the same Log entries and receipts remain, no unfinished export plan survives and the receiver sees no second handoff.

The independent check compares final status, severity, destination and counts for each job. For the interrupted caption batch it compares the outcome and filename for every one of the 60 requests, including the failed photo and each unattempted photo. It also checks that the failure run contains no export records or deliveries.

From the repository root, set `FRAME_REVIEW_TEST_BACKUP_VOLUME` to a writable disposable second volume. A mounted APFS disk image works. Use Python 3 and ExifTool for the [independent file checks](verify-assignment.py). The receiver runs locally with the system Python. No account is needed.

```sh
export FRAME_REVIEW_TEST_BACKUP_VOLUME="${FRAME_REVIEW_TEST_BACKUP_VOLUME:?Choose a disposable second volume}"
trial="$(mktemp -d "${TMPDIR:-/tmp}/Slug-Assignment.XXXXXXXX")"
export SLUG_ASSIGNMENT_FIXTURES="$trial/Fixtures"
swiftc -O -parse-as-library tools/qualification/MakePhotoFixtures.swift -o "$trial/generate"
"$trial/generate" "$SLUG_ASSIGNMENT_FIXTURES" 1500 --unique
export SLUG_ASSIGNMENT_OUTPUT="$trial/Complete"
tools/with-build-lock swift test --scratch-path "$trial/Build" --no-parallel --filter SimulatedAssignmentTests
python3 tools/qualification/verify-assignment.py "$SLUG_ASSIGNMENT_OUTPUT" "$SLUG_ASSIGNMENT_FIXTURES"
export SLUG_ASSIGNMENT_OUTPUT="$trial/Failure"
SLUG_ASSIGNMENT_INTERRUPT=1 swift test --scratch-path "$trial/Build" --skip-build --no-parallel --filter SimulatedAssignmentTests
python3 tools/qualification/verify-assignment.py "$SLUG_ASSIGNMENT_OUTPUT" "$SLUG_ASSIGNMENT_FIXTURES" --interrupted
unset SLUG_ASSIGNMENT_OUTPUT SLUG_ASSIGNMENT_FIXTURES
```

By default the failure run simulates a full disk before backup 751 and caption 31, checks the saved prefix, and undoes the published captions. Both runs keep their files. Each output directory must be new. Its `backup.txt` names the corresponding folder on the second volume. Verify before unmounting it.

To vary the interruption point on a second set of images, export `SLUG_ASSIGNMENT_INTERRUPT_AT=49` before both runs and pass `--interrupt-at 49` to both independent checks. This changes the lost delivery acknowledgment and failed caption to photo 49. Values from 2 through 60 preserve at least one completed change for Undo. The backup test still stops at the card boundary.

The `ASSIGNMENT` log lines give monotonic timestamps in nanoseconds and elapsed seconds from opening Ingest. For a separate paced run, set `SLUG_ASSIGNMENT_CARD_MS=75` to delay each primary publication by 75 ms and use a fresh output path. Record native input and display timing separately. The workspace test measures model availability and automated commands.

## Standalone tools

Compile each Swift tool with `swiftc -O -parse-as-library`, then run its executable with the arguments below. Native input needs Accessibility permission; pixel capture also needs Screen Recording permission.

| Tool | Arguments | Evidence |
| --- | --- | --- |
| `MakePhotoFixtures.swift` | `FOLDER COUNT` | Fixed 1800×1200 JPEGs; 128 distinct patterns; first 41 are distinct |
| `PresentationBenchmark.swift` | `APP FIXTURES OUTPUT` | Event times, captured pixels, settled templates, memory samples, capture cadence |
| `FirstViewportBenchmark.swift` | `APP FIXTURES OUTPUT` | Folder-open to first-photo visible pixels; starts capture before opening the folder |
| `CaptionBenchmark.swift` | `UI_HOST DISPOSABLE_FIXTURES OUTPUT [MODE]` | Save & Next, first typed character, verified save and ExifTool readback |
| `NavigationRepeatProbe.swift` | `UI_HOST FIXTURES OUTPUT [compare]` | Independently recorded delivered events and final eligible target in both directions |
| `FilmstripProbe.swift` | `APP FIXTURES OUTPUT [bottom|left] [compare]` | Click then Right at 50, 200, and 700 ms; observation beyond the double-click interval |
| `FolderDrawerProbe.swift` | `APP FIXTURES OUTPUT` | Native wheel input around the top of the Contact Sheet |
| `ReviewSoak.swift` | `UI_HOST DISPOSABLE_FIXTURES OUTPUT ACTIVE_SECONDS` | Exact caption readback, focus retention, delivered navigation events, Compare at 100% |

The UI host records delivered input as newline-delimited JSON when `FRAME_REVIEW_UI_INPUT_LOG` points inside an authorized disposable folder. Readers also accept older array receipts. Input recording is disabled during performance runs. The caption tool uses a separate `FRAME_REVIEW_UI_SAVE_LOG` for save completion times. Tracing is enabled only for separate diagnostic runs by setting `FRAME_REVIEW_TRACE=YES`.

Use a fresh disposable copy per caption run. The benchmark modifies photos in place and requires ExifTool on `PATH`. Use the Release UI test host with `Frame_000001` through `Frame_000021` first in filename order, empty captions and no existing sidecars. Start from the 2,000-photo JPEG fixtures. For RAW trials, replace the first 21 JPEGs with compatible ARW, CR3, NEF or DNG copies using the same stems. For paired trials retain the JPEGs alongside the RAWs.

Choose `sidecar` (default), `sidecarAndJPEG`, `sidecarAndRAW`, `sidecarRAWAndJPEG`, `jpeg`, `raw` or `rawAndJPEG`. The tool selects the first tile through Accessibility, opens Preview and sends keys only to the test host. Each of 20 Command–] actions starts a timer. `titleMS` and `focusMS` record observation of the next title and an empty focused caption. For the first 19 transitions, `typingMS` includes sending the next caption’s first character and observing it in that field. These measurements include Accessibility and polling overhead.

The test host separately records `verifiedMS` when the save finishes, including requested embeddings and history handling. `saveAndNextMS` is the later of focus and save completion. After the timed sequence, the benchmark requires all 20 successful completion records and reads the exact XMP description from every requested destination with ExifTool. It also checks for unexpected sidecars in image-only modes and confirms focus on frame 21. This protocol differs from the original sidecar benchmark, which polled the on-disk caption inside each timed action.

For diagnosis, set `FRAME_REVIEW_TRACE=YES` on the caption benchmark and capture the `ReviewTrace` category in the `com.degner.framereview` subsystem. Match each row's `issuedNS` to the following `metadata_save_shortcut` and group events by interaction ID. Compare the start and end of each metadata read, write plan and sidecar application with navigation, resumption on the main actor, the focus request and history completion. A focus request can precede native focus. Draft checkpoints run independently. Use untraced pairs for the actual speed comparison.

The presentation and repeat tools send held arrows through the foreground event stream because direct PID delivery can lose autorepeats. Keep the isolated host frontmost. A foreground change during a hold cancels the trial.

Use at least 24 frames for the repeat probe. Both legs start at a checked position and end inside the eligible range. A repeat trial is valid only when the application independently recorded all 20 key-down events. The probe exits with code 3 for incomplete delivery or an incorrect starting position and code 4 for a wrong final photo after all 20 events. The expected photo for the received count is diagnostic only. An incomplete trial never passes. The presentation benchmark's intermediate repeat frames do not establish event delivery or require every obsolete frame to be painted; use the repeat probe to qualify the final eligible target.

The soak pauses when another application becomes foreground, and paused time does not count toward its active duration. Its key events target only the isolated application PID. Use at least 64 fixture photos.

## Performance protocol

Preserve the reviewed Release binary and record binary/source identities. Give baseline copies fresh application identities so saved sessions and caches do not change startup conditions. The UI host supplies fresh defaults and support storage automatically.

Use a 2,000-photo folder created by `MakePhotoFixtures.swift` so all 41 calibration images have distinct pixels. Keep the photos, viewport dimensions, Details visibility, and filmstrip position identical. Alternate baseline/candidate order for at least three matched pairs. Keep builds, tests, instrumentation, and unrelated desktop input out of measured runs. Store raw samples, including unsuccessful trials.

`summarize-presentation.py INPUT... --output OUTPUT` matches each event to the first captured frame whose pixels change to its independently settled target template. Calibration images must be distinct. The scorer excludes the reverse calibration walk, rejects ties, and reports missing targets, nearly uniform blank frames on the patterned fixtures, lost matches, and actual frame-capture gaps. The requested 120 Hz capture rate can exceed the observed cadence.

The completion gate is a repeatable 20% improvement in warm-preview p95, with first viewport, caption latency, and peak memory within 5% or demonstrated measurement uncertainty. A 50 ms warm-preview p95 remains the longer-term target. Keep decode, submission, display-link acknowledgment, and observed pixels separate.

A qualification report must explicitly identify missing authorized camera RAW/JPEG fixtures, incomplete input delivery, unperformed ingest verification, or a soak shorter than the requested duration.

### Matched server releases

Use an owner-only SLUG_TEST_ROOT and TMPDIR on the target volume. The [installation check](slug-install-check.py) takes a signed macOS worker or a pinned Linux Podman image ID and a small JPEG. Build the local CLI with `--product slug-server` and the restricted worker with `--product slug-server-worker`. Run from the checkout matching the first worker.

~~~sh
python3 -IB tools/qualification/slug-install-check.py "$WORKER" "$JPEG" --admin "$ADMIN" --other-patch "$SECOND_WORKER"
~~~

Repeat from the second patch with both workers reversed. The test uses temporary paths containing spaces, checks the launcher and directory pins, refuses administration over SSH and tests different patches, malformed greetings, different major and minor releases, a real save, reconnect and Undo. With `--admin`, it exercises guided setup and checks that repeating setup leaves the receipt intact. Omit it to exercise a manual install. With `--other-patch`, it performs Undo using a different worker. Use `--previous` with a protocol 1 worker for the separate legacy rollback check. The test never edits SSH keys or the live share.

Run the [batch comparison](slug-server-metrics.py) with `--batches`, the release executable and a small JPEG. Add `--progress` to use the Mac app’s requests and measure the intervals between worker replies for both Save and Undo. On Linux use a wrapper with the same three arguments that mounts the supplied folders into the isolated container and forwards stdin and stdout. Time Save and Undo separately for 50, 100, 200, 500 and 2,000 photographs. Check the original bytes after Undo. Compare the sum of the incremental log and final receipt per photo. The test fails when bytes per photo diverge by 20% or more. Compare elapsed times only on the same host under comparable load.

Run [the interruption test](slug-wire-smoke.py) directly against the worker process. On Linux run it inside the builder with the executable copied into the runtime image. Killing a Podman client can leave the worker running. After the first verified companion a pending second intent must block Undo. Without an outstanding intent only the verified companion can be reversed.
