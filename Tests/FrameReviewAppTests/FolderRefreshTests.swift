import AppKit
import CoreGraphics
import CoreServices
import Foundation
import FrameReviewCore
import ImageIO
import os
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewApp

@MainActor
struct FolderRefreshTests {
    @Test func initialScanRunsWhileWatchOpensAndReplaysAnInterveningArrival() async throws {
        let root = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let photos = root.appending(path: "Photos", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: false)
        try Data([1]).write(to: photos.appending(path: "Original.JPG"))
        let workspace = testWorkspace(supportDirectory: root.appending(path: "Support"))
        let tab = addUnwatchedTab(for: photos, to: workspace)
        let entered = OSAllocatedUnfairLock(initialState: false)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal(); workspace.close(tab) }

        workspace.watchFolder(in: tab) { url, recursive, since, notify in
            #expect(!Thread.isMainThread)
            #expect(since != FSEventStreamEventId(kFSEventStreamEventIdSinceNow))
            entered.withLock { $0 = true }
            guard release.wait(timeout: .now() + 10) == .success else {
                Issue.record("The main actor did not release the delayed watch.")
                return nil
            }
            return ReviewFolderWatch.open(url, recursive, since, notify)
        }
        try #require(await eventually { entered.withLock { $0 } })
        workspace.scan(tab)
        await tab.scanTask?.value
        try #require(tab.visible.map(\.filename) == ["Original.JPG"])

        let cursor = FSEventsGetCurrentEventId()
        try Data([2]).write(to: photos.appending(path: "Arrival.JPG"))
        try #require(await eventually { FSEventsGetCurrentEventId() > cursor })
        release.signal()
        #expect(await eventually { Set(tab.visible.map(\.filename)) == ["Arrival.JPG", "Original.JPG"] })
    }

    @Test func replacingAnOpeningWatchCancelsQueuedChangesWithoutWaitingForIt() async throws {
        let root = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = testWorkspace(supportDirectory: root.appending(path: "Support"))
        let tab = addUnwatchedTab(for: root, to: workspace)
        let entered = OSAllocatedUnfairLock(initialState: false)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal(); workspace.close(tab) }

        workspace.watchFolder(in: tab) { url, recursive, since, notify in
            entered.withLock { $0 = true }
            guard release.wait(timeout: .now() + 10) == .success else {
                Issue.record("The main actor did not release the delayed watch.")
                return nil
            }
            notify(.fullScan)
            return ReviewFolderWatch.open(url, recursive, since, notify)
        }
        let old = try #require(tab.watcher)
        try #require(await eventually { entered.withLock { $0 } })
        // Keep the same lease and scope. Only the old watch's cancellation distinguishes it.
        let replacement = Task<Void, Never> {}
        tab.watcher = replacement
        try #require(old.isCancelled)
        release.signal()
        await old.value
        #expect(tab.watcher == replacement)
        #expect(tab.pendingFolderRefresh == nil && tab.debounce == nil && tab.scanTask == nil)
    }

    @Test func queuedFullScanDuringActiveScanUsesDebounceWhileImmediateScanRunsImmediately() async throws {
        let root = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data([1]).write(to: root.appending(path: "A.JPG"))
        let gate = AsyncStream<Void>.makeStream()
        let entered = OSAllocatedUnfairLock(initialState: false)
        defer { gate.continuation.finish() }
        let workspace = testWorkspace(supportDirectory: root.appending(path: "Support")) { url, previous, observe in
            AsyncThrowingStream { continuation in
                Task {
                    entered.withLock { $0 = true }
                    for await _ in gate.stream {}
                    do {
                        for try await batch in PhotoLibrary.scan(url, previousCaptures: previous, observe: observe) {
                            continuation.yield(batch)
                        }
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
            }
        }
        let tab = addUnwatchedTab(for: root, to: workspace)
        defer { workspace.close(tab) }
        workspace.scan(tab)
        try #require(await eventually { entered.withLock { $0 } })
        // Queue a non-immediate fullScan while the first scan is running.
        workspace.scheduleRefresh(tab, change: .fullScan, immediately: false)
        gate.continuation.finish()
        await tab.scanTask?.value
        // Follow-up fullScan must be debounced instead of immediately restarting a second scan.
        #expect(tab.debounce != nil)
        #expect(tab.scanTask == nil)
        tab.debounce?.cancel()
        tab.debounce = nil
    }

    @Test func backgroundChecksFindExternalEditsWithNoFolderWatcher() async throws {
        let root = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let photos = root.appending(path: "Photos", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: false)
        let focusedURL = photos.appending(path: "A.JPG")
        let visibleURL = photos.appending(path: "B.JPG")
        let offscreenURL = photos.appending(path: "C.JPG")
        let sidecar = photos.appending(path: "A.xmp")
        let context = try #require(CGContext(
            data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let image = try #require(context.makeImage())
        for url in [focusedURL, visibleURL, offscreenURL] {
            let writer = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(writer, image, nil)
            try #require(CGImageDestinationFinalize(writer))
        }
        let store = XMPStore()
        let empty = try await store.read(sidecar)
        _ = try await store.apply(XMPPatch(caption: .set("Before")), to: sidecar, expected: empty.version)
        let workspace = testWorkspace(supportDirectory: root.appending(path: "Support"))
        let tab = addUnwatchedTab(for: photos, to: workspace)
        defer { workspace.close(tab) }
        workspace.scan(tab)
        await tab.scanTask?.value
        await workspace.focusedMetadataTask?.value
        let focused = try #require(tab.focused)
        let visible = try #require(tab.captures.first { $0.primary.url == visibleURL })
        let offscreen = try #require(tab.captures.first { $0.primary.url == offscreenURL })
        let directoryRevision = try #require(tab.scanDirectoryRevision)
        #expect(workspace.drafts[focused.id]?.value.caption == "Before")
        await workspace.folderMonitor.check(tab, in: workspace, visible: [visible])
        #expect(tab.scanTask == nil)
        #expect(tab.pendingFolderRefresh == nil)

        func appendByte(at url: URL) throws {
            let file = try FileHandle(forWritingTo: url)
            defer { try? file.close() }
            try file.seekToEnd()
            try file.write(contentsOf: Data([0]))
        }
        try appendByte(at: visibleURL)
        try appendByte(at: offscreenURL)
        let newPacket = try String(contentsOf: sidecar, encoding: .utf8).replacingOccurrences(of: "Before", with: "After!")
        let file = try FileHandle(forWritingTo: sidecar)
        try file.write(contentsOf: Data(newPacket.utf8))
        try file.close()
        #expect(try PhotoLibrary.reviewChanges(in: photos, since: directoryRevision, checking: [focused, visible])
            == .files(["A.xmp", "B.JPG"]))
        await workspace.folderMonitor.check(tab, in: workspace, visible: [visible])
        await (try #require(tab.scanTask)).value
        await workspace.focusedMetadataTask?.value
        #expect(tab.byID[visible.id]?.primary.revision != visible.primary.revision)
        #expect(tab.byID[offscreen.id]?.primary.revision == offscreen.primary.revision)
        #expect(workspace.drafts[focused.id]?.value.caption == "After!")
        await workspace.folderMonitor.check(tab, in: workspace, visible: [offscreen])
        await (try #require(tab.scanTask)).value
        #expect(tab.byID[offscreen.id]?.primary.revision != offscreen.primary.revision)

        let renamedURL = photos.appending(path: "D.JPG")
        try FileManager.default.moveItem(at: offscreenURL, to: renamedURL)
        // A later targeted event for A cannot certify the unreported directory edit.
        workspace.scheduleRefresh(tab, change: .files(["A.JPG"]))
        await (try #require(tab.scanTask)).value
        #expect(tab.captures.map(\.filename) == ["A.JPG", "B.JPG", "C.JPG"])
        await workspace.folderMonitor.check(tab, in: workspace, visible: [])
        await (try #require(tab.debounce)).value
        await tab.scanTask?.value
        #expect(tab.captures.map(\.filename) == ["A.JPG", "B.JPG", "D.JPG"])
        #expect(tab.focused?.id == focused.id)
        #expect(tab.watcher == nil)
    }

    @Test func surveyFolderMonitorChecksFilteredSurveyCapturesWithoutFilmstrip() async throws {
        let root = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let photos = root.appending(path: "Photos", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: false)
        for name in ["A.JPG", "B.JPG", "C.JPG"] {
            try Data([1, 2, 3]).write(to: photos.appending(path: name))
        }

        let workspace = testWorkspace(supportDirectory: root.appending(path: "Support"))
        let tab = addUnwatchedTab(for: photos, to: workspace)
        defer { workspace.close(tab) }
        workspace.scan(tab)
        await tab.scanTask?.value

        let captureA = try #require(tab.captures.first { $0.filename == "A.JPG" })
        let captureC = try #require(tab.captures.first { $0.filename == "C.JPG" })
        workspace.marksStore.setLocalMark(LocalMark(picked: true), for: captureC.id)
        workspace.setFilenameQuery("A", in: tab)
        #expect(tab.visible.map(\.id) == [captureA.id])
        #expect(tab.focused?.id == captureA.id)

        tab.mode = .survey
        workspace.refreshSurvey(in: tab)
        tab.chooseSurvey(captureC.id)
        #expect(tab.previewFocused?.id == captureC.id)

        let previewCaptures = workspace.folderMonitor.visiblePreviewCaptures(in: tab, session: nil)
        #expect(previewCaptures.map(\.id).contains(captureC.id))

        let handle = try FileHandle(forWritingTo: captureC.primary.url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([9]))
        try handle.close()

        await workspace.folderMonitor.check(tab, in: workspace, visible: [])
        await (try #require(tab.scanTask)).value
        #expect(tab.byID[captureC.id]?.primary.revision != captureC.primary.revision)
    }

    @Test(arguments: [false, true])
    func driveEjectionRejectsAnOldScanAndWaitsForTheFreshCompleteListing(remountBeforeScanExits: Bool) async throws {
        let root = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let volume = root.appending(path: "Volume", directoryHint: .isDirectory)
        let photos = volume.appending(path: "Photos", directoryHint: .isDirectory)
        let otherVolume = root.appending(path: "Volume 2", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: otherVolume, withIntermediateDirectories: true)
        let remains = photos.appending(path: "01 Remains.JPG")
        let removed = photos.appending(path: "02 Removed.JPG")
        try Data([1]).write(to: remains)
        try Data([2]).write(to: removed)
        let original = try #require(try await snapshots(in: photos).last)

        let feed = ScanFeed()
        let workspace = testWorkspace(supportDirectory: root.appending(path: "Support"), folderScanner: feed.scan)
        let sibling = addUnwatchedTab(for: otherVolume, to: workspace)
        let tab = addUnwatchedTab(for: photos, to: workspace)
        defer { workspace.close(tab); workspace.close(sibling) }
        workspace.scan(tab)
        try #require(await eventually { feed.requests.count == 1 })
        feed.requests[0].stream.yield(original)
        feed.requests[0].stream.finish()
        await tab.scanTask?.value
        let focus = try #require(tab.captures.first)
        let reference = try #require(tab.captures.last)
        tab.selection = [focus.id, reference.id]
        tab.focus = focus.id
        tab.reference = reference.id

        workspace.scan(tab)
        try #require(await eventually { feed.requests.count == 2 })
        let outdated = try #require(tab.scanTask)
        workspace.reviewVolumeDidUnmount(at: volume)
        #expect(tab.isDriveDisconnected)
        #expect(!tab.canReviewPhotos)
        #expect(sibling.canReviewPhotos)
        #expect(tab.focused == nil)
        #expect(tab.pinned == nil)
        #expect(workspace.currentSelection.isEmpty)
        #expect(!workspace.reviewCommandAction(.tag, surfaceMode: .grid).isEnabled)
        #expect(outdated.isCancelled)
        if remountBeforeScanExits {
            workspace.reviewVolumeDidMount(at: volume)
            #expect(tab.pendingImmediateRefresh)
        }
        feed.requests[1].stream.yield(original)
        feed.requests[1].stream.finish()
        await outdated.value
        #expect(tab.isDriveDisconnected)
        if remountBeforeScanExits {
            try #require(tab.scanTask != nil)
            #expect(tab.debounce == nil)
        }

        try FileManager.default.removeItem(at: removed)
        let added = photos.appending(path: "03 Arrived.JPG")
        try Data([3]).write(to: added)
        for frame in 1...70 {
            try Data([0]).write(to: photos.appending(path: "Extra \(frame).JPG"))
        }
        let batches = try await snapshots(in: photos)
        let partial = try #require(batches.first { !$0.isComplete })
        let fresh = try #require(batches.last)
        if !remountBeforeScanExits { workspace.reviewVolumeDidMount(at: volume) }
        try #require(await eventually { feed.requests.count == 3 })
        #expect(feed.requests[2].previous == nil)
        feed.requests[2].stream.yield(partial)
        await Task.yield()
        #expect(tab.isDriveDisconnected)
        #expect(workspace.currentSelection.isEmpty)
        feed.requests[2].stream.yield(fresh)
        feed.requests[2].stream.finish()
        await tab.scanTask?.value
        #expect(tab.canReviewPhotos)
        #expect(tab.visible == fresh.captures)
        #expect(tab.visible.prefix(2).map(\.filename) == ["01 Remains.JPG", "03 Arrived.JPG"])
        #expect(tab.focused?.id == focus.id)
        #expect(tab.pinned == nil)
        #expect(workspace.currentSelection.map(\.id) == [focus.id])
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_BACKUP_VOLUME"] != nil))
    func automaticReconnectRejectsAReplacementVolumeAtTheSamePath() async throws {
        let backup = try #require(ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_BACKUP_VOLUME"])
        let root = try makeFolder()
        let replacement = URL(filePath: backup, directoryHint: .isDirectory)
            .appending(path: "FrameReview-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: replacement)
        }
        let original = root.appending(path: "Original", directoryHint: .isDirectory)
        let mount = root.appending(path: "Same Name", directoryHint: .isDirectory)
        let photos = mount.appending(path: "Photos", directoryHint: .isDirectory)
        for (volume, name) in [(original, "Original.JPG"), (replacement, "Replacement.JPG")] {
            let folder = volume.appending(path: "Photos", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data([1]).write(to: folder.appending(path: name))
        }
        let originalVolumeID = try #require(IngestDirectorySnapshot(original)?.volumeUUID)
        let replacementVolumeID = try #require(IngestDirectorySnapshot(replacement)?.volumeUUID)
        try #require(originalVolumeID != replacementVolumeID)
        try FileManager.default.createSymbolicLink(at: mount, withDestinationURL: original)

        let initial = try #require(try await snapshots(in: photos).last)
        let feed = ScanFeed()
        let workspace = testWorkspace(supportDirectory: root.appending(path: "Support"), folderScanner: feed.scan)
        let tab = addUnwatchedTab(for: photos, to: workspace)
        defer { workspace.close(tab) }
        workspace.scan(tab)
        try #require(await eventually { feed.requests.count == 1 })
        feed.requests[0].stream.yield(initial)
        feed.requests[0].stream.finish()
        await tab.scanTask?.value
        try #require(tab.captures.map(\.filename) == ["Original.JPG"])

        workspace.reviewVolumeDidUnmount(at: mount)
        try FileManager.default.removeItem(at: mount)
        try FileManager.default.createSymbolicLink(at: mount, withDestinationURL: replacement)
        workspace.reviewVolumeDidMount(at: mount)
        try #require(tab.scanTask == nil)
        workspace.refresh()
        try #require(tab.scanTask == nil)
        #expect(tab.isDriveDisconnected)
        #expect(tab.captures.map(\.filename) == ["Original.JPG"])

        try FileManager.default.removeItem(at: mount)
        try FileManager.default.createSymbolicLink(at: mount, withDestinationURL: original)
        workspace.reviewVolumeDidMount(at: mount)
        try #require(await eventually { feed.requests.count == 2 })
        let interrupted = try #require(tab.scanTask)
        try FileManager.default.removeItem(at: mount)
        try FileManager.default.createSymbolicLink(at: mount, withDestinationURL: replacement)
        let wrongListing = try #require(try await snapshots(in: photos).last)
        feed.requests[1].stream.yield(wrongListing)
        feed.requests[1].stream.finish()
        await interrupted.value
        #expect(tab.isDriveDisconnected)
        #expect(tab.captures.map(\.filename) == ["Original.JPG"])

        let approvedReplacement = replacement.appending(path: "Photos", directoryHint: .isDirectory)
        workspace.completeSidebarFolderReconnect(approvedReplacement, at: photos.path)
        try #require(await eventually { feed.requests.count == 3 })
        feed.requests[2].stream.yield(wrongListing)
        feed.requests[2].stream.finish()
        await tab.scanTask?.value
        #expect(tab.canReviewPhotos)
        #expect(tab.captures.map(\.filename) == ["Replacement.JPG"])
    }

    @Test func busyFolderPublishesProgressAndCoalescesRefreshes() async throws {
        let root = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        for frame in 1...70 {
            try Data([0]).write(to: root.appendingPathComponent("frame-\(frame).jpg"))
        }
        let batches = try await snapshots(in: root)
        let partial = try #require(batches.first { !$0.isComplete })
        let original = try #require(batches.last)
        try Data([1]).write(to: root.appendingPathComponent("frame-71.jpg"))
        let updated = try #require(try await snapshots(in: root).last)
        let feed = ScanFeed()
        let workspace = testWorkspace(supportDirectory: root.appendingPathComponent(".support"), folderScanner: feed.scan)
        let tab = addUnwatchedTab(for: root, to: workspace)
        defer { workspace.close(tab) }

        workspace.refresh()
        let initial = try #require(tab.scanTask)
        try #require(await eventually { feed.requests.count == 1 })
        feed.requests[0].stream.yield(partial)
        try #require(await eventually { tab.visible == partial.captures })
        #expect(tab.isLoading)

        for _ in 0..<20 { workspace.scheduleRefresh(tab) }
        await tab.debounce?.value
        try #require(!initial.isCancelled)
        for _ in 0..<20 { workspace.refresh() }
        try #require(!initial.isCancelled)
        #expect(feed.requests.count == 1)
        #expect(tab.visible == partial.captures)

        feed.requests[0].stream.yield(original)
        feed.requests[0].stream.finish()
        await initial.value
        try #require(await eventually { feed.requests.count == 2 })
        #expect(feed.requests[1].previous == original.captures)
        #expect(tab.visible == original.captures)
        #expect(!tab.isLoading)

        let followUp = try #require(tab.scanTask)
        feed.requests[1].stream.yield(updated)
        feed.requests[1].stream.finish()
        await followUp.value
        #expect(tab.visible == updated.captures)
        #expect(tab.scanTask == nil)
        #expect(feed.requests.count == 2)
    }

    @Test func closesDuringRefreshAndDiscardsPendingRequests() async throws {
        let root = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let feed = ScanFeed()
        let workspace = testWorkspace(supportDirectory: root.appendingPathComponent(".support"), folderScanner: feed.scan)
        let tab = addUnwatchedTab(for: root, to: workspace)
        defer { workspace.close(tab) }

        workspace.refresh()
        let initial = try #require(tab.scanTask)
        try #require(await eventually { feed.requests.count == 1 })
        feed.requests[0].stream.finish(throwing: CocoaError(.fileReadNoSuchFile))
        await initial.value
        #expect(tab.scanError != nil)
        #expect(!tab.isLoading)
        #expect(tab.scanTask == nil)

        workspace.scheduleRefresh(tab)
        let queued = try #require(tab.debounce)
        workspace.refresh()
        let retry = try #require(tab.scanTask)
        await queued.value
        try #require(await eventually { feed.requests.count == 2 })
        #expect(queued.isCancelled)
        #expect(tab.scanError == nil)
        #expect(tab.isLoading)
        workspace.scheduleRefresh(tab)
        workspace.refresh()
        workspace.close(tab)
        await retry.value
        #expect(retry.isCancelled)
        #expect(tab.scanTask == nil)
        #expect(feed.requests.count == 2)
        #expect(workspace.tabs.isEmpty)
    }

    @Test func aFileEventRefreshesOnlyItsCaptureUntilAFullScanIsRequested() async throws {
        let root = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let photos = root.appending(path: "Photos", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: false)
        let raw = photos.appending(path: "Selected.ARW")
        let jpeg = photos.appending(path: "Selected.JPG")
        let unrelated = photos.appending(path: "Unreported.JPG")
        try Data([1]).write(to: raw)
        try Data([2]).write(to: jpeg)
        let workspace = testWorkspace(supportDirectory: root.appending(path: "Support"))
        let tab = addUnwatchedTab(for: photos, to: workspace)
        defer { workspace.close(tab) }
        workspace.scan(tab)
        await tab.scanTask?.value
        let original = try #require(tab.focused)
        try #require(tab.scanRootIdentity != nil)
        tab.selection = [original.id]
        workspace.setFilenameQuery("Selected", in: tab)

        try Data([3]).write(to: jpeg, options: .atomic)
        try Data([4]).write(to: unrelated)
        workspace.scheduleRefresh(tab, change: .files([jpeg.lastPathComponent]))
        await (try #require(tab.scanTask)).value
        #expect(tab.captures.map(\.id) == [original.id])
        #expect(tab.selection == [original.id])
        #expect(tab.focused?.raster?.revision != original.raster?.revision)

        workspace.scheduleRefresh(tab, change: .fullScan)
        let queued = try #require(tab.debounce)
        workspace.scheduleRefresh(tab, change: .files([jpeg.lastPathComponent]))
        #expect(tab.pendingFolderRefresh == .fullScan)
        await queued.value
        await tab.scanTask?.value
        #expect(tab.captures.map(\.filename) == [raw.lastPathComponent, unrelated.lastPathComponent])
        #expect(tab.visible.map(\.id) == [original.id])
        #expect(tab.selection == [original.id])
    }

    @Test func reopeningAnExistingFolderRenewsAccessAndKeepsItsReviewState() async throws {
        let root = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let photos = root.appendingPathComponent("Photos", isDirectory: true)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: false)
        for filename in ["Frame-A.jpg", "Frame-B.jpg", "Reference.jpg"] {
            try Data([0]).write(to: photos.appendingPathComponent(filename))
        }
        let original = try #require(try await snapshots(in: photos).last)
        try Data([1]).write(to: photos.appendingPathComponent("Frame-C.jpg"))
        let updated = try #require(try await snapshots(in: photos).last)
        let focused = try #require(original.captures.first { $0.filename == "Frame-B.jpg" })
        let reference = try #require(original.captures.first { $0.filename == "Reference.jpg" })

        let feed = ScanFeed()
        let workspace = testWorkspace(supportDirectory: root.appendingPathComponent(".support"), folderScanner: feed.scan)
        let tab = addUnwatchedTab(for: photos, to: workspace)
        defer { workspace.close(tab) }
        let oldLease = tab.lease
        workspace.refresh()
        let initial = try #require(tab.scanTask)
        try #require(await eventually { feed.requests.count == 1 })
        feed.requests[0].stream.yield(original)
        feed.requests[0].stream.finish()
        await initial.value
        tab.reverse = true
        workspace.setFilenameQuery("Frame-", in: tab)
        tab.selection = [focused.id, reference.id]
        tab.focus = focused.id
        tab.anchor = focused.id
        tab.reference = reference.id

        let newLease = FolderLease(photos)
        workspace.addTab(newLease)
        #expect(tab.lease === oldLease)
        #expect(tab.scanTask == nil)

        workspace.refresh()
        let stale = try #require(tab.scanTask)
        try #require(await eventually { feed.requests.count == 2 })
        workspace.addTab(newLease, reauthorizing: true)
        #expect(workspace.tabs.count == 1)
        #expect(workspace.activeTab === tab)
        #expect(tab.lease === newLease)
        #expect(stale.isCancelled)
        #expect(tab.isLoading)
        await stale.value

        let refreshed = try #require(tab.scanTask)
        try #require(await eventually { feed.requests.count == 3 })
        #expect(feed.requests[2].previous == original.captures)
        feed.requests[2].stream.yield(updated)
        feed.requests[2].stream.finish()
        await refreshed.value

        #expect(tab.visible.map(\.filename) == ["Frame-C.jpg", "Frame-B.jpg", "Frame-A.jpg"])
        #expect(tab.selection == [focused.id, reference.id])
        #expect(tab.focused == focused)
        #expect(tab.anchor == focused.id)
        #expect(tab.pinned == reference)
        #expect(tab.filenameQuery == "Frame-")
        #expect(tab.scanTask == nil)
        #expect(tab.scanError == nil)
        #expect(!tab.isLoading)
        await workspace.focusedMetadataTask?.value
    }

    @Test func photoToolTipListsOnlyOwnedFilesAndFollowsSaveAndReuse() async throws {
        let root = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let stem = "20230112_SmithsonianCowGas_0218_AtEdge_02"
        for suffix in ["NEF", "jPeG", "XMP", "acr", "TiF", "TiF.c2pa"] {
            try Data([0]).write(to: root.appending(path: "\(stem).\(suffix)"))
        }
        let workspace = testWorkspace(supportDirectory: root.appending(path: ".support"))
        let tab = addUnwatchedTab(for: root, to: workspace)
        let photos = try #require(try await snapshots(in: root).last?.captures)
        #expect(photos.count == 2)
        _ = tab.replaceCaptures(photos, complete: true, marks: [:], ratings: [:])
        let camera = try #require(photos.first { $0.isPair })
        let tiff = try #require(photos.first { $0.filename == "\(stem).TiF" })
        tab.focus = camera.id
        tab.selection = [camera.id]
        let tile = PhotoTile(nibName: nil, bundle: nil)
        let owner = try #require(tile.view as? AccessiblePhotoTile)
        func hover() -> String {
            owner.photoToolTip(at: .zero)?.accessibilityLabel ?? owner.toolTip ?? ""
        }
        func show(_ photo: PhotoCapture) {
            workspace.marksStore.setRating(3, for: photo.id)
            tile.show(capture: photo, request: nil,
                      selected: tab.selection.contains(photo.id), focused: tab.focus == photo.id,
                      workspace: workspace, lease: tab.lease, tab: tab)
        }
        show(camera)
        func size(_ bytes: Int64) -> String { bytes.formatted(.byteCount(style: .file, spellsOutZero: false)) }
        #expect(hover() == """
            RAW + Developed + Sidecar + ACR · 4 files · \(size(4))
            \(stem).NEF · \(size(1))
            \(stem).jPeG · \(size(1))
            \(stem).XMP · \(size(1))
            \(stem).acr · \(size(1))
            """)
        #expect(tile.view.accessibilityLabel() == hover())
        show(tiff)
        let before = hover()
        #expect(before == """
            Developed · \(size(1))
            \(stem).TiF
            Protected by Content Credentials
            First save creates a Sidecar
            \(stem).TiF.xmp
            """)
        #expect(!FileManager.default.fileExists(atPath: tiff.sidecar.path))
        #expect(tab.focus == camera.id)
        #expect(tab.selection == [camera.id])

        // File facts stay in hover. A save warning belongs only in the status bar.
        workspace.marksStore.setError("Metadata could not be saved.", for: tiff.id)
        #expect(hover() == before)
        workspace.marksStore.removeError(for: tiff.id)
        #expect(hover() == before)
        try Data([1]).write(to: tiff.sidecar)
        let refreshed = try #require(try PhotoLibrary.currentCapture(containing: tiff.primary.url))
        tab.publishMetadataCapture(tiff.id) { _ in refreshed }
        #expect(hover() == """
            Developed + Sidecar · 2 files · \(size(2))
            \(stem).TiF · \(size(1))
            \(stem).TiF.xmp · \(size(1))
            Protected by Content Credentials
            Edits go to the Sidecar.
            """)
        tile.prepareForReuse()
        #expect(hover().isEmpty)
        tile.showPendingIngest(filename: "Next.jpg")
        #expect(hover() == "Next.jpg")
        show(camera)
        #expect(!hover().contains("Protected"))
        #expect(!hover().contains("Next"))
    }

    @Test func photoToolTipsDistinguishReadOnlyFilesAndUnrelatedDevelopedImages() async throws {
        let root = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["Proof.jpg", "Proof.tiff", "Proof.xmp", "Proof.HEIC", "Voice.ARW", "Voice.WAV", "A.NEF", "A.DNG"] {
            try Data([0]).write(to: root.appending(path: name))
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: root.appending(path: "Proof.jpg").path)
        let workspace = testWorkspace(supportDirectory: root.appending(path: ".support"))
        let photos = try #require(try await snapshots(in: root).last?.captures)
        func help(_ filename: String) throws -> String {
            let capture = try #require(photos.first { $0.filename == filename })
            return workspace.photoToolTip(for: capture, in: nil).accessibilityLabel
        }
        let size = Int64(1).formatted(.byteCount(style: .file, spellsOutZero: false))
        #expect(try help("Proof.jpg") == "Developed · \(size)\nProof.jpg\nDeveloped is read-only")
        #expect(try help("Proof.tiff") == "Developed · \(size)\nProof.tiff")
        #expect(try help("Proof.HEIC") == "Developed · \(size)\nProof.HEIC\nFirst save creates a Sidecar\nProof.HEIC.xmp")
        #expect(try help("Voice.ARW").hasPrefix("RAW + WAV · 2 files"))
        #expect(try help("Voice.ARW").hasSuffix("Voice.WAV · \(size)"))
        #expect(try help("A.NEF").contains("companion files"))
        let tiff = try #require(photos.first { $0.filename == "Proof.tiff" })
        #expect(PhotoToolTip(capture: tiff, canWrite: false).accessibilityLabel.contains("read-only"))
        workspace.marksStore.entry(for: tiff.id).failedWrites = [
            tiff.primary.url: MetadataWriteIssue(message: "Unable to verify the edit.", publicationUncertain: true)
        ]
        #expect(try !help("Proof.tiff").contains("unconfirmed"))
        #expect(try !help("Proof.jpg").contains("unconfirmed"))
    }

    @Test func aRenewedLeaseRetriesAFailedTileWithTheSameRequest() async throws {
        let root = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = root.appendingPathComponent("Photo.jpg")
        try Data([0]).write(to: photo)
        let snapshot = try #require(try await snapshots(in: root).last)
        let capture = try #require(snapshot.captures.first)
        let request = reviewRequest(capture, representation: .thumbnail, pixels: 128, pairedJPEG: true)
        let workspace = testWorkspace(supportDirectory: root.appendingPathComponent(".support"))
        let tile = PhotoTile(nibName: nil, bundle: nil)
        tile.view.appearance = NSAppearance(named: .aqua)
        tile.showsThumbnailPlaceholder = true
        defer { tile.cancelVisible() }
        let original = FolderLease(root)
        let pixels = try #require(tile.view.subviews.first?.layer)
        let imageBackground = pixels.backgroundColor
        tile.show(capture: capture, request: nil,
                  selected: false, focused: false, workspace: workspace, lease: original)
        #expect(tile.view.accessibilityLabel()?.contains("Photo.jpg") == true)
        #expect(tile.view.accessibilityHelp() == "Thumbnail loading")
        #expect(pixels.backgroundColor != imageBackground)

        tile.show(capture: capture, request: request,
                  selected: false, focused: false, workspace: workspace, lease: original)
        #expect(pixels.contents == nil)
        try #require(await eventually { tile.imageState == .failed })
        #expect(tile.view.accessibilityHelp() == "Thumbnail unavailable")
        #expect(tile.view.accessibilityLabel()?.contains("Thumbnail unavailable") == true)

        let context = try #require(CGContext(
            data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let image = try #require(context.makeImage())
        let writer = try #require(CGImageDestinationCreateWithURL(photo as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(writer, image, nil)
        try #require(CGImageDestinationFinalize(writer))

        tile.show(capture: capture, request: request,
                  selected: false, focused: false, workspace: workspace, lease: original)
        #expect(tile.imageState == .failed)
        let renewed = FolderLease(root)
        tile.show(capture: capture, request: request,
                  selected: true, focused: true, workspace: workspace, lease: renewed)
        #expect(tile.view.accessibilityHelp() == "Current photo, Thumbnail loading")
        try #require(await eventually { tile.imageState == .displayed })
        #expect(pixels.contents != nil)
        #expect(pixels.backgroundColor == imageBackground)
        #expect(tile.view.accessibilityHelp() == "Current photo")
        #expect(tile.view.accessibilityLabel()?.contains("Thumbnail unavailable") == false)
        tile.prepareForReuse()
        #expect(pixels.contents == nil)
        #expect(tile.view.accessibilityHelp() == nil)
    }

    @Test func aHEIFTileDisplaysAReadyPrimaryRenditionWhenTheGridShrinks() async throws {
        let root = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = root.appendingPathComponent("Photo.heic")
        let context = try #require(CGContext(
            data: nil, width: 576, height: 288, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let image = try #require(context.makeImage())
        let writer = try #require(CGImageDestinationCreateWithURL(photo as CFURL, UTType.heic.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(writer, image, nil)
        try #require(CGImageDestinationFinalize(writer))
        let snapshot = try #require(try await snapshots(in: root).last)
        let capture = try #require(snapshot.captures.first)

        let workspace = testWorkspace(supportDirectory: root.appendingPathComponent(".support"))
        let lease = FolderLease(root)
        let larger = reviewRequest(capture, representation: .thumbnail, pixels: 512, pairedJPEG: true)
        let ready = try await workspace.media.image(for: larger, priority: .visible)
        let tile = PhotoTile(nibName: nil, bundle: nil)
        tile.view.appearance = NSAppearance(named: .aqua)
        tile.showsThumbnailPlaceholder = true
        defer { tile.cancelVisible() }
        let pixels = try #require(tile.view.subviews.first?.layer)
        var displayed = 0
        tile.imageReady = { displayed += 1 }
        tile.show(capture: capture, request: larger,
                  selected: false, focused: false, workspace: workspace, lease: lease)
        #expect(tile.imageState == .displayed)
        // HEIF can decode with alpha. Keep its matte while sharpening the displayed image.
        let imageBackground = pixels.backgroundColor
        #expect(imageBackground == nil || imageBackground?.alpha == 1)

        let upgrade = reviewRequest(capture, representation: .thumbnail, pixels: 576, pairedJPEG: true)
        tile.show(capture: capture, request: upgrade,
                  selected: false, focused: false, workspace: workspace, lease: lease)
        #expect(tile.imageState == .needsLoad)
        #expect(pixels.contents != nil)
        #expect(pixels.backgroundColor == imageBackground)
        #expect(tile.view.accessibilityHelp() == nil)

        let smaller = reviewRequest(capture, representation: .thumbnail, pixels: 320, pairedJPEG: true)
        #expect(workspace.media.peekCachedImage(for: smaller) == nil)
        tile.show(capture: capture, request: smaller,
                  selected: false, focused: false, workspace: workspace, lease: lease)
        #expect(tile.imageState == .displayed)
        #expect(displayed == 2)
        #expect(workspace.media.peekCachedGridThumbnail(for: smaller)?.image === ready.image)
        #expect(workspace.media.peekCachedImage(for: smaller) == nil)
    }

    @Test func renewingTheLeaseRetriesUncachedMarksAndACleanFocusedErrorAfterAnUnchangedScan() async throws {
        let root = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let photos = root.appendingPathComponent("Photos", isDirectory: true)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: false)
        let context = try #require(CGContext(
            data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let image = try #require(context.makeImage())
        for filename in ["A.jpg", "B.jpg"] {
            let url = photos.appendingPathComponent(filename)
            let writer = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(writer, image, nil)
            try #require(CGImageDestinationFinalize(writer))
        }
        let sidecar = photos.appendingPathComponent("B.xmp")
        let store = XMPStore()
        let originalSidecar = try await store.read(sidecar)
        _ = try await store.apply(XMPPatch(rating: .set(4), label: .set("Red")), to: sidecar, expected: originalSidecar.version)
        let original = try #require(try await snapshots(in: photos).last)
        let feed = ScanFeed()
        let workspace = testWorkspace(supportDirectory: root.appendingPathComponent(".support"), folderScanner: feed.scan)
        let tab = addUnwatchedTab(for: photos, to: workspace)
        defer { workspace.close(tab) }
        workspace.refresh()
        let initial = try #require(tab.scanTask)
        try #require(await eventually { feed.requests.count == 1 })
        feed.requests[0].stream.yield(original)
        feed.requests[0].stream.finish()
        await initial.value
        await workspace.focusedMetadataTask?.value
        let focused = try #require(tab.focused)
        let unread = try #require(tab.captures.first { $0.filename == "B.jpg" })
        #expect(focused.filename == "A.jpg")
        let cleanVersion = try #require(workspace.draftStore.session(for: focused.id).revision)
        try #require(workspace.drafts[focused.id]?.isDirty == false)

        let manager = FileManager.default
        defer { try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: photos.path) }
        try manager.setAttributes([.posixPermissions: 0o000], ofItemAtPath: photos.path)
        workspace.loadFocusedMetadata(force: true)
        let blockedFocus = try #require(workspace.focusedMetadataTask)
        tab.sort = .rating
        workspace.loadAllReviewMarks(tab)
        let blockedMarks = try #require(tab.allRatingsTask)
        await blockedFocus.value
        await blockedMarks.value
        #expect(workspace.metadataErrors[focused.id] != nil)
        #expect(workspace.draftStore.session(for: focused.id).revision == cleanVersion)
        #expect(workspace.ratingVersions[unread.id] == nil)
        #expect(workspace.ratings[unread.id] == nil)

        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: photos.path)
        workspace.loadAllReviewMarks(tab)
        let stale = try #require(tab.allRatingsTask)
        let previousLayout = tab.layoutGeneration
        let lease = FolderLease(photos)
        workspace.addTab(lease, reauthorizing: true)
        #expect(stale.isCancelled)
        #expect(!tab.metadataLoading)
        let refreshed = try #require(tab.scanTask)
        try #require(await eventually { feed.requests.count == 2 })
        for try await scan in PhotoLibrary.scan(photos, previousCaptures: original.captures) where scan.isComplete {
            #expect(scan.isUnchanged)
            feed.requests[1].stream.yield(scan)
        }
        feed.requests[1].stream.finish()
        await refreshed.value
        await tab.allRatingsTask?.value
        await workspace.focusedMetadataTask?.value

        #expect(tab.lease === lease)
        #expect(tab.layoutGeneration > previousLayout)
        #expect(workspace.metadataErrors[focused.id] == nil)
        #expect(workspace.draftStore.session(for: focused.id).revision == cleanVersion)
        #expect(workspace.ratingVersions[unread.id] != nil)
        #expect(workspace.ratings[unread.id] == 4)
        #expect(workspace.reviewLabels[unread.id]?.portable == "Red")
        #expect(!tab.metadataLoading)
    }

    @Test func renamePreventsAnIntermediateSnapshotFromClearingSelectionOrReference() async throws {
        let root = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let intermediate = try #require(try await snapshots(in: root).last)
        try Data([0]).write(to: root.appendingPathComponent("old.jpg"))
        let original = try #require(try await snapshots(in: root).last)
        let selected = try #require(original.captures.first)
        let feed = ScanFeed()
        let workspace = testWorkspace(supportDirectory: root.appendingPathComponent(".support"), folderScanner: feed.scan)
        let tab = addUnwatchedTab(for: root, to: workspace)
        defer { workspace.close(tab) }
        workspace.refreshHistory()
        await workspace.historyTask?.value

        workspace.refresh()
        let initial = try #require(tab.scanTask)
        try #require(await eventually { feed.requests.count == 1 })
        feed.requests[0].stream.yield(original)
        feed.requests[0].stream.finish()
        await initial.value
        tab.choose(selected.id, extending: false, toggling: false)
        tab.reference = selected.id

        workspace.beginRename()
        let draft = try #require(workspace.renameDraft)
        draft.prefix = "Renamed_"
        await workspace.previewTransfer(draft)?.value
        try #require(draft.plan != nil)
        workspace.refresh()
        let stale = try #require(tab.scanTask)
        try #require(await eventually { feed.requests.count == 2 })
        feed.requests[1].stream.yield(intermediate)
        feed.requests[1].stream.finish()
        let confirmation = try #require(workspace.commitTransfer(draft))

        workspace.scheduleRefresh(tab)
        workspace.refresh()
        #expect(tab.isRenaming)
        #expect(stale.isCancelled)
        await stale.value
        await confirmation.value
        await workspace.transferTask?.value
        try #require(await eventually { feed.requests.count == 3 })
        #expect(feed.requests[2].previous == original.captures)
        #expect(!tab.isRenaming)
        let renamed = try #require(try await snapshots(in: root).last)
        let capture = try #require(renamed.captures.first)
        #expect(capture.filename == "Renamed_0001.jpg")
        let current = try #require(tab.scanTask)
        feed.requests[2].stream.yield(renamed)
        feed.requests[2].stream.finish()
        await current.value
        #expect(tab.selection == [capture.id])
        #expect(tab.focused == capture)
        #expect(tab.pinned == capture)
        #expect(tab.scanTask == nil)
        await workspace.historyTask?.value
        await workspace.writeTask?.value
    }

    @Test func interruptedRenameNeverRestartsDuringTheFirstScanThroughASymlinkedAncestor() async throws {
        let root = try makeFolder()
        let manager = FileManager.default
        defer { try? manager.removeItem(at: root) }
        let actualParent = root.appendingPathComponent("actual", isDirectory: true)
        let actual = actualParent.appendingPathComponent("child", isDirectory: true)
        let aliasParent = root.appendingPathComponent("alias", isDirectory: true)
        let alias = aliasParent.appendingPathComponent("child", isDirectory: true)
        try manager.createDirectory(at: actual, withIntermediateDirectories: true)
        try manager.createSymbolicLink(at: aliasParent, withDestinationURL: actualParent)
        let original = actual.appendingPathComponent("old.jpg")
        try Data([1]).write(to: original)
        let previous = try #require(try await snapshots(in: actual).last)

        let feed = ScanFeed()
        let workspace = testWorkspace(supportDirectory: root.appendingPathComponent(".support"), folderScanner: feed.scan)
        let service = try #require(workspace.operations)
        let job = try await service.planRename(groups: [[original]], recipe: RenameRecipe(prefix: "Renamed_"))
        let item = try #require(job.items.first)
        let tab = addUnwatchedTab(for: alias, to: workspace)
        defer { workspace.close(tab) }
        try #require(tab.lease.url.path != item.source.deletingLastPathComponent().path)
        workspace.refreshHistory()
        await workspace.historyTask?.value
        let persisted = try #require(try await service.job(id: job.id))

        workspace.refresh()
        let initial = try #require(tab.scanTask)
        try #require(await eventually { feed.requests.count == 1 })
        #expect(tab.isLoading)
        #expect(tab.captures.isEmpty)
        #expect(try await workspace.readTransferRecovery(jobID: persisted.id)?.job.id == persisted.id)
        #expect(workspace.transferTask == nil)
        #expect(!tab.isRenaming && !initial.isCancelled)
        feed.requests[0].stream.yield(previous)
        feed.requests[0].stream.finish()
        await initial.value
        #expect(feed.requests.count == 1)
        #expect(FileManager.default.fileExists(atPath: original.path))
        #expect(!FileManager.default.fileExists(atPath: item.destination.path))
        #expect(!tab.isLoading)
        await workspace.historyTask?.value
        await workspace.writeTask?.value
    }

    private func addUnwatchedTab(for root: URL, to workspace: Workspace) -> ReviewTab {
        let tab = ReviewTab(lease: FolderLease(root))
        workspace.folderTabs.append(tab)
        workspace.folderTabs.activate(tab.id)
        return tab
    }

    private func makeFolder() throws -> URL {
        let root = testPrivateDirectory
            .appendingPathComponent("frame-review-refresh-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    private func snapshots(in root: URL) async throws -> [FolderScan] {
        var batches: [FolderScan] = []
        for try await batch in PhotoLibrary.scan(root) { batches.append(batch) }
        return batches
    }

    private func eventually(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }

    @MainActor
    private final class ScanFeed {
        typealias Continuation = AsyncThrowingStream<FolderScan, any Error>.Continuation
        var requests: [(previous: [PhotoCapture]?, stream: Continuation)] = []

        func scan(
            _ root: URL, previous: [PhotoCapture]?, observe: (@Sendable (FolderScanMilestone) -> Void)?
        ) -> AsyncThrowingStream<FolderScan, any Error> {
            let (stream, continuation) = AsyncThrowingStream<FolderScan, any Error>.makeStream()
            requests.append((previous, continuation))
            return stream
        }
    }
}
