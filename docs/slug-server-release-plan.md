# Slug: Server implementation plan

**Implementation plan.** Version 0.2.0 (build 83) includes the shared release check and the Mac and Linux administration commands. Deployment and distribution are pending. The [development guide](development.md#versioning) records the new versioning rule. The [website plan](slug-server-website-plan.md) covers downloads and setup.

Use the terminal on Linux and macOS today. Build the optional Mac window on the same operations.

## 1. Make patch updates compatible

**Match the first two numbers.** For now, any Slug: 0.2.x works with any Slug: Server 0.2.x. Either computer can receive fixes first. Any feature change or breaking change moves both products to the next release, such as 0.3.0. This applies even if the feature changes only the main app.

| Slug: | Slug: Server | Result |
| --- | --- | --- |
| 0.2.7 | 0.2.0 | Connect. The Mac has a newer patch. |
| 0.2.0 | 0.2.7 | Connect. The server has a newer patch. |
| 0.3.0 | 0.2.7 | Ask the owner to update the server to 0.3.x. |
| 0.2.7 | 0.3.0 | Ask the photographer to update Slug: to 0.3.x. |

**Transition to 0.2.0.** The compatibility change and shared CLI belong to the same set of changes since 0.1.76 (82). Use 0.3.0 for the next feature or breaking change after this set is pushed. Existing 0.1.x releases cannot make the patch compatibility promise. For example, 0.1.76 introduced folder commands that 0.1.75 cannot read. Update the server and the Macs that use it together for the transition.

### Shared check

1. Read `MARKETING_VERSION` from [Version.xcconfig](../Config/Version.xcconfig) through the [existing build settings](../Package.swift) for both the Mac and Linux. Send the full version in the existing greeting in both directions. Use [the same source for the release tools](../tools/slug-server/release.py).
2. Define the comparison once in [SlugWire](../Sources/SlugWire/SlugWire.swift). Parse three numeric components and compare the first two exactly. Use it in [the app](../Sources/FrameReviewCore/SlugConnection.swift) and [the worker](../Sources/SlugWorker/SlugWorker.swift). Patch and build numbers are useful for diagnostics. Keep the preview renderer’s cache key separate.
3. Accept the release as a whole. Remove the separate protocol number as a compatibility decision and retire feature switches used only to support older releases. Keep actual permissions, writer availability, file checks and recovery safeguards. The picker, Contact Sheet, reconnect and `--slug-check` all use the same decision.
4. Refuse mismatched, missing or invalid versions before listing, watching or editing. Close the refused connection. Show both versions when available and say which computer needs an update. Keep pairings, shortcuts, drafts and pending jobs intact. An unrelated SSH failure keeps its own explanation.

### Prove it on both hosts

**Checks on 29 December 2026.** On macOS, the 0.2.0 (83) worker and a temporary 0.2.7 (90) test build each undid the other’s saved caption. The launcher refused administration commands and different releases. Repeating setup preserved the receipt. The app tests covered recovery after a patch change without submitting a second save. The source archive matched the checkout. The [SSH check](../tools/qualification/slug-ssh-check.py) exercised real restricted keys and disposable installations on macOS APFS and Linux ext4. The two clients exchanged write access and the second could Undo the first client’s edit after an update. Both hosts restored the previous launcher after a failed update and withdrew access with the photo disk offline.

The Mac worker suite passed 98 tests and the Linux worker suite passed 99, including all four camera fixtures. A Mac SSH client using a simulated 0.2.7 greeting connected to the 0.2.0 Linux worker, requested a preview and saved a caption. The host confirmed the sidecar and unchanged JPEG bytes. Btrfs and distribution builds still need qualification.

Use [ServerChannelTests](../Tests/FrameReviewCoreTests/ServerChannelTests.swift) and [HistoryParityTests](../Tests/SlugWorkerTests/HistoryParityTests.swift) with the table above. Include 0.2.0 versus 0.20.0, a different major version, legacy greetings and different build numbers for the same release. A refused connection cannot regain access through a watch or write retry.

Use the [disposable runners](development.md#build-and-test), [installation check](../tools/qualification/slug-install-check.py) and [wire smoke test](../tools/qualification/slug-wire-smoke.py) with two separately built patches. Exercise both directions over restricted SSH on Mac APFS and Linux Btrfs and ext4. Keep exact checks of each artifact against its own manifest.

- Open the same shortcut, view a preview, rate, caption, reconnect and Undo. Verify restored bytes and untouched companions. A second Mac stays read-only while the first writes.
- Lose a save reply, update only the app and reopen. Use the [pending job](../Sources/FrameReviewApp/Server/PendingServerSave.swift) to check the original receipt. Verify one submission even after a second disconnect. Keep uncertain results visible.
- Update only the worker. Verify earlier receipts, interrupted logs, Trash and Undo on disposable copies. A patch must preserve these records in both directions. If it cannot, increase the minor version.

Update the [design reference](design-reference.md#slug-server), [photographer’s guide](slug-server.md#prepare-a-host), [operator guide](../tools/slug-server/README.md), [maintenance notes](slug-server-maintenance.md) and [release instructions](development.md#publish-a-github-release) alongside the implementation and regression tests.

## 2. Build one command-line interface for both hosts

**Available from source.** The [host CLI](../Sources/SlugServerCLI/main.swift) uses [SlugServerAdmin](../Sources/SlugServerAdmin) for installation, pairing and management. Each private installation serves one folder. The [operator guide](../tools/slug-server/README.md) covers setup, access and recovery. The same [worker](../Sources/SlugServer/main.swift) runs [photo operations](../Sources/SlugWorker/SlugWorker.swift) for either host. SSH starts it on demand.

| Command on either host | Planned Mac window | Same result |
| --- | --- | --- |
| `slug-server setup` | Set Up | Check prerequisites and guide the owner through the first share. |
| `slug-server install` | Install | Install the verified local release and check the worker. |
| `slug-server share` | Share Folder… | Approve a folder, record its identity and report actual access. |
| `slug-server pair` | Pair a Mac… | Show connection details and authorize one verified client public key for that share. |
| `slug-server status` | Overview | Show the CLI version, chosen share, paired Macs, sessions, folder access and recovery storage. |
| `slug-server check` | Check Setup | Verify the launcher, folder, permissions and worker. Report separately whether a client has connected. |
| `slug-server revoke` | Remove a Mac… | Withdraw one Mac’s access without disturbing other keys or shares. |
| `slug-server unshare` | Stop Sharing… | Retire the share and retain photographs and recovery records. |
| `slug-server update` | Check for Updates… | Verify an update and apply it when work is settled. |

Connect the future Mac window to the same Swift module and configuration. Keep validation, permissions, error messages and changes to disk in that module. A change made through either interface must appear in the other on refresh. The Mac window never needs to parse terminal output.

Keep administration local to the host. The restricted SSH command still starts only the photo worker. A photographer’s key cannot invoke setup, change a share, launch an arbitrary command or manage Docker. Preserve existing manual installations and recognize them before creating new state.

**Platform differences.** Keep the same setup steps and photo commands. The [Mac launcher](../tools/slug-server/launch-macos.sh) runs a signed native worker on APFS. The [Linux launcher](../tools/slug-server/launch-linux.sh) runs a pinned container on Btrfs or ext4. Install the Linux management command on the host, outside the worker container. Check the serving account’s file ownership on Mac. Linux’s optional [shared archive mode](slug-server.md#shared-archive-ownership) can also handle files owned by another user. Report these differences where they affect the selected folder.

**Acceptance test.** Use the same terminal steps on clean hosts and existing installations. Repeat setup, pair two clients, run a preview, caption, Undo, upload, download, rename and restore, then revoke one client and update. Check that the other client still connects. Verify a restricted key cannot run administration commands. Repeat after closing every Mac management window.

## 3. Coordinate feature releases and ship fixes independently

**Patch release.** Allow [release preparation](../tools/publish-release.py) to package either product independently. A fix in Slug: can ship through the App Store while the server stays on an earlier patch. Keep the app and embedded RAW helper on the same full version and build.

**Feature or breaking change.** Prepare the app and both server packages together. Verify matching server downloads before releasing the app. An automatic update to a new minor version can interrupt remote access until the archive owner updates the server. Explain that in the release notes and on both download pages. Keep earlier downloads available.

Before changing releases, finish active work, resolve pending edits with the installed pair and close sessions. Keep the previous binaries, approved directory identities, keys, receipts and recovery files. Verify the new pair on test copies. Roll back only if the earlier software can read the current state. Never overwrite newer work.

Record the full version, build, revision, checksums and Linux image digest in the release manifest. Use versioned server links so a server-only release cannot break the website’s [latest app download](https://docs.github.com/en/repositories/releasing-projects-on-github/linking-to-releases).

## 4. Add a native Mac window

Deliver **Slug-Server.pkg** from the Slug: website. Install the command-line tool, a small **Slug: Server** management app and the signed worker together. The owner can use Terminal, the window or both. Neither interface needs to stay open. Sign the executables with Developer ID Application, sign the package with Developer ID Installer, notarize it and staple the ticket. Test a browser download on a clean Mac, including an offline installation. Follow [Apple’s packaging guidance](https://developer.apple.com/documentation/xcode/packaging-mac-software-for-distribution).

1. **Share Folder…** Choose an APFS folder. Show the account that will serve it. Verify access through that account, including ownership needed to replace existing files. Never change photo ownership during setup. Keep private state outside the photographs. Reuse the [Mac launcher](../tools/slug-server/launch-macos.sh) checks. Detect an existing share before creating another receipt directory or writer lock for the same archive.
2. **Enable access.** Guide the owner through [Remote Login](https://support.apple.com/guide/mac-help/allow-a-remote-computer-to-access-your-mac-mchlp1066/mac) for the intended ordinary account. Keep existing access choices intact. Explain what enabling SSH permits. Do not silently enable access or request blanket disk permissions.
3. **Pair a Mac…** Copy the host, account and public host key together. Let the photographer paste them into [Add Server Folder](../Sources/FrameReviewApp/Server/AddServerFolderView.swift), verify the host fingerprint and return only the client public key. The owner confirms the Mac and folder. Authorize that key for the fixed Slug command only. Keep manual entry for existing hosts. Independent roots need separate identities. Preserve existing profiles and isolate new pairings even when host and account match.
4. **Check the connection.** Browse from the paired Mac, open a preview and verify a caption and Undo on a disposable photo. Report the access actually observed. The owner can quit the manager. SSH starts the worker on demand.
5. **Manage access and updates.** Show shared folders, paired Macs, active sessions, stored recovery data and available updates. Revocation removes only the selected key, blocks new connections and closes that Mac’s sessions after accepted work settles. Report any remaining access. Offer **Check for Updates…** in the manager. Stage a verified update until affected shares are idle, then switch worker and checksum together. Preserve configuration on upgrade. Uninstall removes Slug access and software while retaining photographs and recovery records.

**Acceptance test.** Complete the same setup entirely in the window. Then create a share in Terminal, pair a Mac in the window, verify access in Terminal and revoke it in the window. Repeat in reverse. Confirm a single share, a single writer lock and the same receipts throughout. Check a missing drive, a replaced folder and an existing manual installation.

## 5. Deliver Linux and connect the App Store client

**Linux.** Build and test the existing [Docker worker](../tools/slug-server/Dockerfile) for each published architecture. Review redistribution requirements for included libraries. Provide a prebuilt image, a versioned setup bundle and source fallback. Have setup [pull by digest](https://docs.docker.com/reference/cli/docker/image/pull/#pull-an-image-by-digest-immutable-identifier), verify the selected platform and build, then pin the resulting local image ID used by the [launcher](../tools/slug-server/launch-linux.sh). Keep network access off inside the running worker, use an ordinary account and mount only the share and private state. Keep shared ownership opt-in. Test clean setup, restricted access, upgrades and rollback with the same compatibility matrix.

**App Store.** Keep Slug: useful on its own. Add one help link in the server picker to the [proposed connection instructions](slug-server-website-plan.md). Keep installation and updates on the host. Verify key generation, host verification, restricted SSH, reconnect and local-only use in the sandboxed distribution build. Give App Review a working isolated demo share and instructions with sample photos. Check [Apple’s review guidelines](https://developer.apple.com/app-store/review/guidelines/#hardware-compatibility) before submission.

## Review each change

| Governing principle | Expected behavior | Regression test |
| --- | --- | --- |
| [Keep safeguards proportionate](design-philosophy.md#keep-safeguards-proportionate) | Patches within a release work together. A different minor release needs an update. | Check both directions with 0.2.0 and 0.2.7. Reject 0.3.0 before listing. |
| [Define each command once](design-philosophy.md#define-each-command-once) | Linux and Mac offer the same administration commands. The Mac window manages the same shares. | Run the same setup on both hosts. Switch between Terminal and the Mac window during setup and verify the access from a paired Mac. |
| [Account for every edit](design-philosophy.md#slug-server) | Recovery reports what reached disk, with no second submission. | Replay stored evidence from earlier releases and compare files, receipts and Undo. |
| [Protect the photographs and archive](design-philosophy.md#1-protect-the-photographs-and-the-archive) | Each approved Mac gets only its intended share. Updating or revoking access leaves the archive intact. | Exercise wrong roots, changed keys, competing writers, package replacement and rollback on both hosts. |
