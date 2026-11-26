import CoreGraphics
import Foundation
import FrameReviewCore
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewApp

@MainActor
struct FolderRefreshTests {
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
        let workspace = Workspace(supportDirectory: root.appendingPathComponent(".support"), folderScanner: feed.scan)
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
        let workspace = Workspace(supportDirectory: root.appendingPathComponent(".support"), folderScanner: feed.scan)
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
        let workspace = Workspace(supportDirectory: root.appending(path: "Support"))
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
        let workspace = Workspace(supportDirectory: root.appendingPathComponent(".support"), folderScanner: feed.scan)
        let tab = addUnwatchedTab(for: photos, to: workspace)
        defer { workspace.close(tab) }
        let oldLease = tab.lease
        workspace.refresh()
        let initial = try #require(tab.scanTask)
        try #require(await eventually { feed.requests.count == 1 })
        feed.requests[0].stream.yield(original)
        feed.requests[0].stream.finish()
        await initial.value
        tab.selection = [focused.id, reference.id]
        tab.focus = focused.id
        tab.anchor = focused.id
        tab.reference = reference.id
        tab.reverse = true
        workspace.setFilenameQuery("Frame-", in: tab)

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

    @Test func aRenewedLeaseRetriesAFailedTileWithTheSameRequest() async throws {
        let root = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = root.appendingPathComponent("Photo.jpg")
        try Data([0]).write(to: photo)
        let snapshot = try #require(try await snapshots(in: root).last)
        let capture = try #require(snapshot.captures.first)
        let request = reviewRequest(capture, representation: .thumbnail, pixels: 128, pairedJPEG: true)
        let workspace = Workspace(supportDirectory: root.appendingPathComponent(".support"))
        let tile = PhotoTile(nibName: nil, bundle: nil)
        let original = FolderLease(root)
        tile.show(capture: capture, request: request, mark: LocalMark(), rating: nil,
                  selected: false, focused: false, workspace: workspace, lease: original)
        try #require(await eventually { tile.imageState == .failed })

        let context = try #require(CGContext(
            data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let image = try #require(context.makeImage())
        let writer = try #require(CGImageDestinationCreateWithURL(photo as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(writer, image, nil)
        try #require(CGImageDestinationFinalize(writer))

        tile.show(capture: capture, request: request, mark: LocalMark(), rating: nil,
                  selected: false, focused: false, workspace: workspace, lease: original)
        #expect(tile.imageState == .failed)
        let renewed = FolderLease(root)
        tile.show(capture: capture, request: request, mark: LocalMark(), rating: nil,
                  selected: false, focused: false, workspace: workspace, lease: renewed)
        try #require(await eventually { tile.imageState == .displayed })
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

        let workspace = Workspace(supportDirectory: root.appendingPathComponent(".support"))
        let lease = FolderLease(root)
        let larger = reviewRequest(capture, representation: .thumbnail, pixels: 512, pairedJPEG: true)
        let ready = try await workspace.media.image(for: larger, priority: .visible)
        let tile = PhotoTile(nibName: nil, bundle: nil)
        var displayed = 0
        tile.imageReady = { displayed += 1 }
        tile.show(capture: capture, request: larger, mark: LocalMark(), rating: nil,
                  selected: false, focused: false, workspace: workspace, lease: lease)
        #expect(tile.imageState == .displayed)

        let smaller = reviewRequest(capture, representation: .thumbnail, pixels: 320, pairedJPEG: true)
        #expect(workspace.media.peekCachedImage(for: smaller) == nil)
        tile.show(capture: capture, request: smaller, mark: LocalMark(), rating: nil,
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
        let workspace = Workspace(supportDirectory: root.appendingPathComponent(".support"), folderScanner: feed.scan)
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
        let cleanVersion = try #require(workspace.draftVersions[focused.id])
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
        #expect(workspace.draftVersions[focused.id] == cleanVersion)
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
        #expect(workspace.draftVersions[focused.id] == cleanVersion)
        #expect(workspace.ratingVersions[unread.id] != nil)
        #expect(workspace.ratings[unread.id] == 4)
        #expect(workspace.portableLabels[unread.id] == "Red")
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
        let workspace = Workspace(supportDirectory: root.appendingPathComponent(".support"), folderScanner: feed.scan)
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
        let draft = try #require(workspace.dialog)
        let service = try #require(workspace.operations)
        draft.plan = try await service.previewRename(groups: draft.groups, recipe: RenameRecipe(prefix: "Renamed_"))
        workspace.refresh()
        let stale = try #require(tab.scanTask)
        try #require(await eventually { feed.requests.count == 2 })
        feed.requests[1].stream.yield(intermediate)
        feed.requests[1].stream.finish()
        workspace.commitTransfer(draft)
        let transfer = try #require(workspace.transferTask)

        workspace.scheduleRefresh(tab)
        workspace.refresh()
        #expect(tab.isRenaming)
        #expect(stale.isCancelled)
        await stale.value
        await transfer.value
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

    @Test func resumedRenameHoldsTheFirstScanThroughASymlinkedAncestor() async throws {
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
        let workspace = Workspace(supportDirectory: root.appendingPathComponent(".support"), folderScanner: feed.scan)
        let service = try #require(workspace.operations)
        let job = try await service.planRename(groups: [[original]], recipe: RenameRecipe(prefix: "Renamed_"))
        let item = try #require(job.items.first)
        let tab = addUnwatchedTab(for: alias, to: workspace)
        defer { workspace.close(tab) }
        try #require(tab.lease.url.path != item.source.deletingLastPathComponent().path)
        workspace.refreshHistory()
        await workspace.historyTask?.value
        let persisted = try #require(workspace.unfinishedTransferJobs.first { $0.id == job.id })

        workspace.refresh()
        let initial = try #require(tab.scanTask)
        try #require(await eventually { feed.requests.count == 1 })
        #expect(tab.isLoading)
        #expect(tab.captures.isEmpty)
        workspace.retry(persisted)
        let transfer = try #require(workspace.transferTask)
        #expect(tab.isRenaming)
        #expect(initial.isCancelled)

        feed.requests[0].stream.yield(previous)
        feed.requests[0].stream.finish()
        await initial.value
        #expect(tab.captures.isEmpty)
        await transfer.value
        try #require(await eventually { feed.requests.count == 2 })
        #expect(!tab.isRenaming)
        #expect(feed.requests[1].previous == nil)

        let refreshed = try #require(try await snapshots(in: alias).last)
        let capture = try #require(refreshed.captures.first)
        #expect(capture.filename == "Renamed_0001.jpg")
        let followUp = try #require(tab.scanTask)
        feed.requests[1].stream.yield(refreshed)
        feed.requests[1].stream.finish()
        await followUp.value
        #expect(tab.visible == [capture])
        #expect(!tab.isLoading)
        await workspace.historyTask?.value
        await workspace.writeTask?.value
    }

    private func addUnwatchedTab(for root: URL, to workspace: Workspace) -> ReviewTab {
        let tab = ReviewTab(lease: FolderLease(root))
        workspace.tabs.append(tab)
        workspace.activeID = tab.id
        return tab
    }

    private func makeFolder() throws -> URL {
        let root = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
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
