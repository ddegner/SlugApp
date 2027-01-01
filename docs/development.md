# Developing Slug:

The **[design philosophy](design-philosophy.md)** sets the priorities. The **[design reference](design-reference.md)** describes what the photographer can expect. Keep one rule for local and server folders, with any difference beside the action it affects. The [source code](../Sources) explains how it works. Use the [verification checklist](verification-checklist.md) to check the behavior. If a plan, review or old test disagrees, follow the philosophy and reference.

[Review a feature change](#reviewing-a-feature-change) · [Document guide](#document-guide) · [Run](#run) · [Versioning](#versioning) · [Build and test](#build-and-test) · [Publish a release](#publish-a-github-release)

## Reviewing a feature change

For each significant feature change, answer all three questions in the pull request or change summary. Include changes to command targets, file handling and recovery even when the interface looks the same.

For a new design decision, describe the task, options and concrete risk that settled it. Use the [seven priorities in order](verification-checklist.md#additional-checks-for-the-seven-priorities). If they lead to incompatible answers, record the unresolved case for David to decide. Follow the [rule for changing the philosophy](../AGENTS.md).

| Required for review | Example from a batch caption edit |
| --- | --- |
| **Governing principle** — Which [priority](design-philosophy.md#principles-in-order-of-priority) decides the issue, and why? | [Do what was commanded](design-philosophy.md#2-do-what-was-commanded). Opening C must never redirect a caption meant for A and B. |
| **Expected behavior** — What does the photographer do, what changes and what stays untouched? | Edit the caption for A and B, then try to preview C. [Apply](design-reference.md#batch-edits-and-pastes) opens C immediately while the caption saves to A and B. Discard opens C without writing. C’s caption stays unchanged either way. |
| **Regression test** — Which test would catch a mistake, and what does it check? | The [batch edit test](../Tests/FrameReviewAppTests/BatchTemplateReviewTests.swift) `inspectionWaitsForAChoiceOnBatchEditsAndPastes` covers the choice. For the [timing check](verification-checklist.md#captions-and-metadata), delay the save, start typing on C, then fail the save. Check that A and B retain their edit and C keeps its new text and cursor. |

When intended behavior changes, update the [rule](design-reference.md), relevant [regression cases](verification-checklist.md#regression-cases) and tests with the code. Check the same outcome in both locations where supported. Cite an existing test when it already covers the change. Leave the reference alone for implementation-only changes. Report what passed, failed or went untested.

## Document guide

| Status | How to use these documents |
| --- | --- |
| **Current specification** | Read the [philosophy](design-philosophy.md) first. Look up [folders](design-reference.md#open-and-browse-folders), [review](design-reference.md#review-photographs), [command targets](design-reference.md#targets), [metadata](design-reference.md#metadata), [file operations](design-reference.md#ingest-and-organize-files), [delivery](design-reference.md#export-print-and-deliver), [jobs](design-reference.md#jobs), [controls](design-reference.md#interface) and [server access](design-reference.md#slug-server) by task. |
| **Verification checklist** | Choose [checks by task](verification-checklist.md#regression-cases) and [measure a whole assignment](verification-checklist.md#measure-a-whole-assignment) when comparing workflows. |
| **Guides** | For photographers, see [installation](download-and-support.md), the [user guide](guide.md), [Find Commands](command-search.md), [location data](offline-location-packs.md) and [export extensions](export-extensions.md). For implementation details, see [review architecture](swiftui-review-architecture.md) and [Print Layout](photo-printing.md). |
| **Feature comparisons** | The [normal and remote folder matrix](folder-feature-matrix.md) compares review, editing, delivery and recovery in macOS folders and Slug Server at the time of the review. |
| **Slug: Server proposals** | The [implementation plan](slug-server-release-plan.md) starts with compatibility across patch updates. The [website plan](slug-server-website-plan.md) includes draft copy and setup pages for Mac and Linux. |
| **Proposals** | Use the [interaction review](interaction-review.md), [window examples](window-design-principles.md), [command ideas](command-palette-ideas.md), [tethered review and card ingest research](tethering-research.md) and [functional design](workflow-research/06-functional-design.md) to explore alternatives. They also describe existing behavior for comparison. |
| **Historical plans and reviews** | The [implementation plan](implementation-plan.md), [Mac refactor](slug-architecture-plan.md), [working notes](frame-review-working-notes.md), [SwiftUI checkpoint](swiftui-implementation-status.md), [codebase report](codebase-recon-report.md), [Antigravity review](antigravity-review.md) and [sidebar follow-up](sidebar-review-followup.md) explain earlier decisions. The [workflow research](workflow-research/README.md) describes another app. |
| **Verification records** | [Local results](verification.md), [Save & Next timings](save-and-next.md), [format qualification](jpeg-raw-compatibility.md) and [fixture results](jpeg-raw-fixture-matrix.md) describe specific runs. Use the [benchmark method](benchmark-method.md) and [qualification procedures](../tools/qualification/README.md) to repeat them. |

Label new plans and reviews at the top. If a document mixes findings and proposals, mark them separately. When a proposal is adopted, link it to the updated reference, checklist and tests. Some historical records link to local build artifacts that are absent from a fresh checkout.

## Run

Build this checkout and open `Build/Release/Slug:.app`, or open `SlugApp.xcodeproj` in Xcode 27.2 and run the **SlugApp** scheme. The app targets macOS 27 on arm64. The local build uses sandboxed folder access. Reauthorize a folder through **Open Folder** if a rebuilt app loses access to a bookmark.

## Versioning

While Slug: is at `0.X.Y`, choose the next `MARKETING_VERSION` in [Version.xcconfig](../Config/Version.xcconfig) by checking compatibility with Slug: Server in both directions.

- **Increase the patch number `Y` by default.** This includes new features, interface changes, fixes and maintenance when either the Mac app or the server can update first. For example, 0.7.0 becomes 0.7.1.
- **Increase the minor number `X` only when a change breaks compatibility between Slug: and Slug: Server.** Reset `Y` to zero and coordinate both upgrades. For example, if a new command or recovery record makes either upgrade order unsafe, 0.7.1 becomes 0.8.0.

The [server check](design-reference.md#slug-server) accepts different patches only when the first two version numbers match. Test the new app with earlier server patches and the new server with earlier app patches. Commands, stored receipts and Undo must work in both directions.

Check both version numbers against the last push. Increase `CURRENT_PROJECT_VERSION` once per pushed change set and count a prepared increase once. The app and its RAW helper must match exactly.

## Build and test

Run one local Slug build at a time. The Swift, model, UI and update test runners and Mac server builder share a [per-user build lock](../tools/with-build-lock) across checkouts and temporary directories. For a direct build, prefix the command with `tools/with-build-lock` as shown below. A waiting command starts when the previous command exits, even on failure. Each build keeps its own compiler settings. Builds started in the Xcode interface or with bare commands bypass the lock.

Edit [Config/Version.xcconfig](../Config/Version.xcconfig) to change the app name, subhead, About text, version, or build number. The app and its RAW preview service share the version settings.

```sh
tools/with-build-lock xcodebuild -project SlugApp.xcodeproj -scheme SlugApp -configuration Release \
  -derivedDataPath Build/DerivedData CONFIGURATION_BUILD_DIR="$PWD/Build/Release" build
tools/qualification/run-tests.sh
```

The [Swift test runner](../tools/qualification/run-tests.sh) removes its build and temporary files on exit. Pass `--filter SuiteName` for a targeted run.

For desktop UI tests, use [`tools/qualification/run-ui-tests.sh`](../tools/qualification/README.md#automated-checks). It runs the test app outside Documents and discards the result bundle by default. Set `SLUG_UI_RESULT_BUNDLE` to a new `.xcresult` path to keep screenshots or failure details.

Create temporary app and core fixtures under `testTemporaryDirectory`. Use `testDefaults(for:)` for settings shared by a reopened workspace, or pass `testDefaultsDomain(_:)` to `UserDefaults(suiteName:)` for a separate suite. Keep fixture teardown close to creation so long runs can release space early. The process removes any late writes. Use the [cleanup tests](../Tests/FrameReviewAppTests/TestCleanupTests.swift) to check run isolation.

Release builds strip unused code and symbols before signing. Keep `Slug:.app.dSYM` and `FrameReviewRawPreviewService.xpc.dSYM` from the same build for crash reports. Xcode writes both beside the app. Use Debug when attaching the debugger.

The Release app links the `FrameReviewCore` Swift package. The test suite exercises progressive folder scans, companion grouping, stale source protection, media decoding and caches, XMP round-trips, and interrupted APFS operations. Use disposable media and destination folders for additional tests.

Format smoke tests covered Sony a7 III ARW, Canon EOS R CR3, Nikon Z 6 NEF, Fujifilm X-T4 RAF, and Ricoh GR III DNG. Other camera models depend on macOS decoder support.

### Mac distribution builds

Use **SlugApp / Release** for the Mac App Store. This target has no Sparkle dependency, setup action, installer entitlement or update controls. It also remains the default local build. Use **SlugGitHub / GitHub** for direct distribution. Keep their product directories separate.

~~~sh
tools/with-build-lock xcodebuild -project SlugApp.xcodeproj -scheme SlugGitHub -configuration GitHub \
  -derivedDataPath Build/GitHubDerivedData build
tools/qualification/run-update-tests.sh
~~~

The GitHub scheme [downloads the pinned Sparkle binary](../tools/sparkle.py) on the first build, checks the SHA-256 from the upstream package manifest, and prepares its Info.plist and entitlements from the shared inputs in `Build/Sparkle`. Only this target embeds the framework and license. Use Xcode Archive and Developer ID export to sign all nested services, including the Sparkle helpers. See [Sparkle’s sandbox signing guide](https://sparkle-project.org/documentation/sandboxing/#code-signing). Verify both Slug and the RAW service against `Config/Version.xcconfig` before distribution.

The disposable update runner builds both schemes from a clean copy, inspects the binaries, signatures, entitlements and versions, and exercises Sparkle’s callbacks and signed files with a temporary key. Run `tools/qualification/run-tests.sh --filter ExportQuitTests` for the exporter wait. Before the first public rollout, test a signed upgrade between two builds on a test Mac. Cancel Quit during an export, then finish and quit. Confirm that the receipt is complete and the new app and RAW service open on the next launch.

### Build and sign a server release

Use one clean revision and fresh output paths. Run the [Mac suite and isolated SSH tests](../tools/qualification/README.md#slug-server) on APFS and Linux ext4 and Btrfs. Check compatibility and rollback with the previous patch. Keep the previous signed artifacts.

On Apple silicon set `SIGNING_IDENTITY` to the Developer ID Application certificate fingerprint. The builder signs the host CLI, worker and detached manifest with distinct identifiers. For distribution export `INSTALLER_IDENTITY` for the Developer ID Installer certificate and `NOTARY_PROFILE` for the Apple keychain profile. The second command submits the package to Apple, staples the ticket and checks distribution policy. Run it only when preparing a distribution.

~~~sh
tools/slug-server/build.sh "$MAC_RELEASE"
tools/slug-server/package-macos.sh "$MAC_RELEASE" "$SERVER_PKG"
~~~

The [Linux workflow](../.github/workflows/slug-server-linux.yml) uses native Intel and ARM runners weekly and on demand. It tests with a disposable signer and retains unsigned candidates for seven days. For a local build run `tools/slug-server/build.sh "$LINUX_RELEASE"` in a clean rootless Podman environment on each architecture. Leave `SLUG_SIGNING_KEY` unset for unsigned output. Never put a production signing key in CI. The [source bundle](../tools/slug-server/bundle.py) is the allowed container build context.

Verify the build run and source revision. Check `source-id` against `python3 -IB tools/slug-server/source-id.py`, review the image dependencies and validate the exact files on both architectures. In each trusted release folder verify `SHA256SUMS` and use the separate release signing key on the signing host.

~~~sh
shasum -a 256 -c SHA256SUMS &&
ssh-keygen -Y sign -f "$RELEASE_SIGNING_KEY" -n slug-server-release SHA256SUMS
~~~

Distribute the public key and fingerprint independently. Follow [Linux signature verification](slug-server-operations.md#verify-a-linux-download) and the [security update routine](slug-server-operations.md#security-updates). Test a clean setup and an idle upgrade with the final signed files. A download should require neither the compiler nor a container build.

### Publish a GitHub release

Use the **SlugGitHub** archive. Sign and notarize Slug and staple the app ticket before creating the ZIP. Use `ditto -c -k --sequesterRsrc --keepParent "$APP" "$APP_ZIP"` to preserve the framework links. Use the package and signed, unpacked Linux release directories from the same revision. Use an independently trusted allowed_signers file. Prepare the complete set locally first.

The release signer uses the Sparkle login Keychain account `com.degner.framereview.github`. The signing key owner should keep an encrypted offline recovery copy using Sparkle’s [key management tools](https://sparkle-project.org/documentation/#3-seal-your-updates-for-security). Write directly to an encrypted volume, keep its unlock secret separately and keep private material out of the checkout, CI, chat and logs. Test recovery in an isolated account on a trusted Mac. Compare `Build/Sparkle/bin/generate_keys --account com.degner.framereview.github -p` with the shipping app’s `SUPublicEDKey` before relying on the backup. The publisher requires a match. Losing the key may require a coordinated key rotation.

~~~sh
python3 -IB tools/publish-release.py "$TAG" "$APP_ZIP" --notes-file release-notes.md \
  --server-pkg "$SERVER_PKG" --linux-amd64 "$INTEL_RELEASE" --linux-arm64 "$ARM_RELEASE" \
  --linux-signers "$SIGNERS" --prepare-only Build/ReleaseAssets
~~~

The publisher checks the Mac app and RAW service versions, the package ticket and signer, the extracted CLI and worker, both signed Linux manifests, image IDs, processor architectures and the source fingerprint. Keep `Slug-macOS-arm64.zip`, `Slug-Server.pkg`, both `Slug-Server-linux-ARCH.tar.gz` archives, `Slug-Server-source.tar.gz`, their checksums, `appcast.xml` and `Slug-Server-version.json` together. The JSON file supplies the server advisory.

The publisher signs the final ZIP and the appcast. Each appcast points to that tag’s ZIP. Clients read `releases/latest/download/appcast.xml` and compare `CFBundleVersion`. Leave stable releases on Sparkle’s default channel. `--prerelease` marks both the GitHub release and its appcast entry (channel `beta`). The current client subscribes only to stable releases. A future beta client will need a feed that includes prereleases.

Only run without --prepare-only when ready to upload with the authenticated GitHub CLI. Use --draft to leave the verified files in a draft. Use --target for the build commit when creating a missing tag and --prerelease for a prerelease. With no draft option the publisher publishes after verifying all uploads. Resume an interrupted upload with the same command and signed artifacts. Preserve the stable filenames used by the download links.

After GitHub accepts draft creation, the publisher rechecks a missing listing after 1, 2 and 4 seconds and reports each wait. If the draft is still absent, inspect GitHub Releases before resuming. The publisher never repeats the create in that run. API errors, conflicting releases, uploads and publication failures stop immediately.
