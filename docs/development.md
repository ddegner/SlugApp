# Developing Slug:

[Photographer’s guide](guide.md)

**[Design manifesto](design-philosophy.md)** · [Design reference](design-reference.md) · [Interface and interaction](design-reference.md#interface) · [Jobs and failure handling](design-reference.md#jobs) · [Code structure](design-reference.md#code)

[Download and support](download-and-support.md) · [Implementation plan](implementation-plan.md) · [Workflow research](workflow-research/README.md) · [Benchmarks](benchmark-method.md) · [Local verification](verification.md) · [Antigravity critique](antigravity-review.md)

## Run

Build this checkout and open `Build/Release/Slug:.app`, or open `SlugApp.xcodeproj` in Xcode 27.2 and run the **SlugApp** scheme. The app targets macOS 27 on arm64. The local build uses sandboxed folder access. Reauthorize a folder through **Open Folder** if a rebuilt app loses access to a bookmark.

## Build and test

Edit [Config/Version.xcconfig](../Config/Version.xcconfig) to change the app name, subhead, About text, version, or build number. The app and its RAW preview service share the version settings.

```sh
xcodebuild -project SlugApp.xcodeproj -scheme SlugApp -configuration Release \
  -derivedDataPath Build/DerivedData CONFIGURATION_BUILD_DIR="$PWD/Build/Release" build
swift test --no-parallel
```

For desktop UI tests, use [`tools/qualification/run-ui-tests.sh`](../tools/qualification/README.md#automated-checks). It runs the test app from a temporary directory so the runner can work without access to Documents.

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
