# Developing Slug:

The **[design philosophy](design-philosophy.md)** sets the priorities. The **[design reference](design-reference.md)** is the current specification for behavior, code responsibilities and verification. If a plan, review or old test disagrees, follow these two documents.

[Review a feature change](#reviewing-a-feature-change) · [Document guide](#document-guide) · [Run](#run) · [Build and test](#build-and-test) · [Publish a release](#publish-a-github-release)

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
| **Proposals** | Use the [interaction review](interaction-review.md), [window examples](window-design-principles.md), [command ideas](command-palette-ideas.md), [tethered review and card ingest research](tethering-research.md) and [functional design](workflow-research/06-functional-design.md) to explore alternatives. They also describe existing behavior for comparison. |
| **Historical plans and reviews** | The [implementation plan](implementation-plan.md), [Mac refactor](slug-architecture-plan.md), [working notes](frame-review-working-notes.md), [SwiftUI checkpoint](swiftui-implementation-status.md), [codebase report](codebase-recon-report.md), [Antigravity review](antigravity-review.md) and [sidebar follow-up](sidebar-review-followup.md) explain earlier decisions. The [workflow research](workflow-research/README.md) describes another app. |
| **Verification records** | [Local results](verification.md), [Save & Next timings](save-and-next.md), [format qualification](jpeg-raw-compatibility.md) and [fixture results](jpeg-raw-fixture-matrix.md) describe specific runs. Use the [benchmark method](benchmark-method.md) and [qualification procedures](../tools/qualification/README.md) to repeat them. |

Label new plans and reviews at the top. If a document mixes findings and proposals, mark them separately. When a proposal is adopted, link it to the updated reference and tests. Some historical records link to local build artifacts that are absent from a fresh checkout.

## Run

Build this checkout and open `Build/Release/Slug:.app`, or open `SlugApp.xcodeproj` in Xcode 27.2 and run the **SlugApp** scheme. The app targets macOS 27 on arm64. The local build uses sandboxed folder access. Reauthorize a folder through **Open Folder** if a rebuilt app loses access to a bookmark.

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

Use a Mac with Xcode and an authenticated GitHub CLI. Sign Slug: with Developer ID, notarize it with Apple, and staple the ticket to the app before creating the final ZIP. Run the publisher with the release tag and release notes.

```sh
python3 tools/publish-release.py v0.1.17 /path/to/signed-app.zip --notes-file release-notes.md
```

The command verifies the archived app’s Developer ID signature and stapled ticket, then runs Apple’s pre-distribution checks. It stages `Slug-macOS-arm64.zip` and its matching `.zip.sha256` file, verifies both uploads in the GitHub draft, and publishes the release. Keep the ZIP name the same on every release so the download link in the README always fetches the latest version.

Pass `--target <build-commit>` to create a missing tag from the build's source. Use `--prerelease` for a prerelease or `--draft` to leave the verified release in Drafts. If an upload is interrupted, rerun the same command to resume the draft. For a local check, `--prepare-only Build/ReleaseAssets` writes both files without contacting GitHub.
