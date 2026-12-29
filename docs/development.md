# Developing Slug:

The **[design philosophy](design-philosophy.md)** sets the priorities. The **[design reference](design-reference.md)** is the current specification for behavior, code responsibilities and verification. If a plan, review or old test disagrees, follow these two documents.

[Review a feature change](#reviewing-a-feature-change) · [Document guide](#document-guide) · [Run](#run) · [Versioning](#versioning) · [Build and test](#build-and-test) · [Publish a release](#publish-a-github-release)

## Reviewing a feature change

For each significant feature change, answer all three questions in the pull request or change summary. Include changes to command targets, file handling and recovery even when the interface looks the same.

| Required for review | Example from a batch caption edit |
| --- | --- |
| **Governing principle** — Which [priority](design-philosophy.md#principles-in-order-of-priority) decides the issue, and why? | [Do what was commanded](design-philosophy.md#2-do-what-was-commanded). Opening C must never redirect a caption meant for A and B. |
| **Expected behavior** — What does the photographer do, what changes and what stays untouched? | Edit the caption for A and B, then try to preview C. [Apply](design-reference.md#keep-the-keyboard-with-the-work) saves the caption to A and B before opening C. Discard opens C without writing. C’s caption stays unchanged either way. |
| **Regression test** — Which test would catch a mistake, and what does it check? | The [batch edit test](../Tests/FrameReviewAppTests/BatchTemplateReviewTests.swift) `inspectionWaitsForAChoiceOnBatchEditsAndPastes` checks the files before the decision, the saved or discarded edit and the photo that opens in Preview. |

If the intended behavior changes, update the [design reference](design-reference.md) and the corresponding tests with the code. Cite an existing test when it already covers the change. Use the [regression cases](design-reference.md#regression-cases) to plan additional checks. Report what passed, failed or went untested.

## Document guide

| Status | How to use these documents |
| --- | --- |
| **Current specification** | Read the [philosophy](design-philosophy.md) first. Look up [interface cues](design-reference.md#interface), [keyboard behavior](design-reference.md#interaction), [command targets](design-reference.md#targets), [metadata](design-reference.md#metadata), [jobs](design-reference.md#jobs), [code ownership](design-reference.md#code) and [verification criteria](design-reference.md#verification) in the reference. |
| **Guides** | For photographers, see [installation](download-and-support.md), the [user guide](guide.md), [Find Commands](command-search.md), [location data](offline-location-packs.md) and [export extensions](export-extensions.md). For implementation details, see [review architecture](swiftui-review-architecture.md) and [Print Layout](photo-printing.md). |
| **Feature comparisons** | The [normal and remote folder matrix](folder-feature-matrix.md) compares review, editing, delivery and recovery in macOS folders and Slug Server at the time of the review. |
| **Slug: Server proposals** | The [implementation plan](slug-server-release-plan.md) starts with compatibility across patch updates. The [website plan](slug-server-website-plan.md) includes draft copy and setup pages for Mac and Linux. |
| **Proposals** | Use the [interaction review](interaction-review.md), [window examples](window-design-principles.md), [command ideas](command-palette-ideas.md), [tethered review and card ingest research](tethering-research.md) and [functional design](workflow-research/06-functional-design.md) to explore alternatives. They also describe existing behavior for comparison. |
| **Historical plans and reviews** | The [implementation plan](implementation-plan.md), [Mac refactor](slug-architecture-plan.md), [working notes](frame-review-working-notes.md), [SwiftUI checkpoint](swiftui-implementation-status.md), [codebase report](codebase-recon-report.md), [Antigravity review](antigravity-review.md) and [sidebar follow-up](sidebar-review-followup.md) explain earlier decisions. The [workflow research](workflow-research/README.md) describes another app. |
| **Verification records** | [Local results](verification.md), [Save & Next timings](save-and-next.md), [format qualification](jpeg-raw-compatibility.md) and [fixture results](jpeg-raw-fixture-matrix.md) describe specific runs. Use the [benchmark method](benchmark-method.md) and [qualification procedures](../tools/qualification/README.md) to repeat them. |

Label new plans and reviews at the top. If a document mixes findings and proposals, mark them separately. When a proposal is adopted, link it to the updated reference and tests. Some historical records link to local build artifacts that are absent from a fresh checkout.

## Run

Build this checkout and open `Build/Release/Slug:.app`, or open `SlugApp.xcodeproj` in Xcode 27.2 and run the **SlugApp** scheme. The app targets macOS 27 on arm64. The local build uses sandboxed folder access. Reauthorize a folder through **Open Folder** if a rebuilt app loses access to a bookmark.

## Versioning

While Slug: is at `0.X.Y`, the main app and Slug: Server share the same minor release `0.X`. Choose the increase in [Version.xcconfig](../Config/Version.xcconfig) from the changes since the last push.

- **Any feature change or breaking change in either product** increases `X` and resets `Y` to zero. For example, 0.2.7 becomes 0.3.0.
- **Compatible fixes and maintenance only** increase `Y`. For example, 0.2.7 becomes 0.2.8.

Increase `CURRENT_PROJECT_VERSION` once per pushed change set as usual. Count a prepared increase once. The app and its RAW helper must match exactly.

The [server check](design-reference.md#slug-server) accepts any two patches of the same major and minor release starting with 0.2.0. Update existing 0.1.x installations and their clients together for this transition. Keep commands, stored receipts and Undo compatible across patches.

## Build and test

Edit [Config/Version.xcconfig](../Config/Version.xcconfig) to change the app name, subhead, About text, version, or build number. The app and its RAW preview service share the version settings.

```sh
xcodebuild -project SlugApp.xcodeproj -scheme SlugApp -configuration Release \
  -derivedDataPath Build/DerivedData CONFIGURATION_BUILD_DIR="$PWD/Build/Release" build
tools/qualification/run-tests.sh
```

The [Swift test runner](../tools/qualification/run-tests.sh) removes its build and temporary files on exit. Pass `--filter SuiteName` for a targeted run. Direct `swift test --no-parallel` also cleans up test fixtures and preferences on normal process exit, but keeps SwiftPM’s incremental build.

For desktop UI tests, use [`tools/qualification/run-ui-tests.sh`](../tools/qualification/README.md#automated-checks). It runs the test app outside Documents and discards the result bundle by default. Set `SLUG_UI_RESULT_BUNDLE` to a new `.xcresult` path to keep screenshots or failure details.

Create temporary app and core fixtures under `testTemporaryDirectory`. Use `testDefaults(for:)` for settings shared by a reopened workspace, or pass `testDefaultsDomain(_:)` to `UserDefaults(suiteName:)` for a separate suite. Keep fixture teardown close to creation so long runs can release space early. The process removes any late writes. Use the [cleanup tests](../Tests/FrameReviewAppTests/TestCleanupTests.swift) to check run isolation.

Release builds strip unused code and symbols before signing. Keep `Slug:.app.dSYM` and `FrameReviewRawPreviewService.xpc.dSYM` from the same build for crash reports. Xcode writes both beside the app. Use Debug when attaching the debugger.

The Release app links the `FrameReviewCore` Swift package. The test suite exercises progressive folder scans, companion grouping, stale source protection, media decoding and caches, XMP round-trips, and interrupted APFS operations. Use disposable media and destination folders for additional tests.

Format smoke tests covered Sony a7 III ARW, Canon EOS R CR3, Nikon Z 6 NEF, Fujifilm X-T4 RAF, and Ricoh GR III DNG. Other camera models depend on macOS decoder support.

### Publish a GitHub release

Build the app, its RAW helper and both workers from one clean revision. Increase both values in Config/Version.xcconfig for the release and use fresh build directories. Verify each artifact against its own full version and build. The current combined archive packages one revision. For a local installation with the management CLI, build a [host release](../tools/slug-server/README.md#set-up-from-a-trusted-source-tree) on each platform. Use the [isolated SSH check](../tools/qualification/README.md#slug-server) on both. Build the administration tool with `--product slug-server` and the restricted worker with `--product slug-server-worker`. Only the worker goes in `--server-worker`. Run the full Mac tests and qualify the [two host installations](../tools/slug-server/README.md) before distribution.

On Apple silicon, sign the release worker using the same Developer ID as Slug with identifier com.degner.slug-server. Record the fingerprint from source-id.py and the full image ID from the tested Linux host. Use those recorded values when packaging. Sign the app, notarize the distribution with Apple and staple the app ticket before making its ZIP. Keep the exact signed worker for retries.

~~~sh
codesign --force --options runtime --timestamp --identifier com.degner.slug-server --sign "$SIGNING_IDENTITY" "$WORKER"
"$WORKER" --version
"$WORKER" --build
python3 -IB tools/slug-server/source-id.py
python3 -IB tools/publish-release.py "$TAG" "$APP_ZIP" --notes-file release-notes.md \
  --server-worker "$WORKER" --server-image "$QUALIFIED_IMAGE_ID" \
  --server-source-id "$QUALIFIED_SOURCE_SHA256" --prepare-only Build/ReleaseAssets
~~~

The local check validates the app and embedded helper versions, signatures, app ticket and distribution policy. It checks the signed arm64 worker, release source fingerprint and Docker ID format. Keep Slug-macOS-arm64.zip and Slug-Server.tar.gz with their matching SHA-256 files. The server archive contains checksums, a manifest, both launchers, the macOS worker, Linux sources and operator instructions. Extract a clean copy, verify SHA256SUMS and run the [installation check](../tools/qualification/slug-install-check.py) before publishing.

Only run without --prepare-only when ready to upload with the authenticated GitHub CLI. Use --draft to leave the verified files in a draft. Use --target for the build commit when creating a missing tag and --prerelease for a prerelease. With no draft option the publisher publishes after verifying all uploads. Resume an interrupted upload with the same command and signed artifacts. Preserve the stable filenames used by the download links.
