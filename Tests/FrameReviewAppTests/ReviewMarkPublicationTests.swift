import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

@MainActor
struct ReviewMarkPublicationTests {
    @Test func folderTagCountRequiresReadableTagsAndIncludesLocalAndQueuedChoices() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, reader) = (fixture.workspace, fixture.tab, fixture.reader)
        let photos = Array(tab.captures.prefix(4))
        tab.replaceCaptures(photos, complete: true, marks: [:], ratings: [:])
        let store = workspace.marksStore
        store.setLocalMark(LocalMark(picked: true), for: photos[1].id)
        workspace.folderTabs.activate(tab.id)
        let first = Task { await workspace.loadViewportReviewMarks(photos, in: tab) }
        let batch = try await reader.batch(0)
        try #require(batch == photos)
        #expect(workspace.knownTagCount(in: tab) == nil)
        reader.complete(0, values: [
            .init(rating: nil, label: nil, tagged: true),
            .init(rating: nil, label: nil),
            .init(rating: nil, label: nil, unreadable: [.rating]),
            .init(rating: nil, label: nil, unreadable: [.tag])
        ])
        await first.value
        #expect(workspace.knownTagCount(in: tab) == nil)

        let last = Task { await workspace.loadViewportReviewMarks([photos[3]], in: tab) }
        _ = try await reader.batch(1)
        reader.complete(1, values: [.init(rating: nil, label: nil)])
        await last.value
        #expect(workspace.knownTagCount(in: tab) == 2)
        let command = UUID()
        store.showQueuedMark(.tag(false), command: command, for: photos[1].id)
        #expect(workspace.knownTagCount(in: tab) == 1)
        _ = store.finishQueuedMark(command, for: photos[1].id)
        #expect(workspace.knownTagCount(in: tab) == 2)
        try Data([1, 2]).write(to: photos[3].primary.url, options: .atomic)
        let changed = try await scanTestCaptures(in: fixture.photos)
        tab.replaceCaptures(Array(changed.prefix(4)), complete: true, marks: [:], ratings: [:])
        #expect(workspace.knownTagCount(in: tab) == nil)
    }

    @Test(arguments: [false, true], [false, true])
    func tagReadFailureBelongsToTheUnreadablePhoto(unreadableFirst: Bool, clearingFolder: Bool) async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, reader) = (fixture.workspace, fixture.tab, fixture.reader)
        tab.enabledRatings = ReviewTab.allRatings
        workspace.transferWorkflow.reservations = [:]
        workspace.preferences.metadataWriteMode = .sidecar
        let readable = tab.captures[0], unreadable = tab.captures[1]
        let targets = unreadableFirst ? [unreadable, readable] : [readable, unreadable]
        let task = try #require(workspace.registerReviewMark(
            clearingFolder ? .tag(false) : nil, for: targets, in: tab, mode: .grid, clearingFolder: clearingFolder
        ))
        let batch = try await reader.batch(0)
        reader.complete(0, values: batch.map { $0 == readable ? .init(rating: 4, label: nil, tagged: true) : nil })
        await task.value
        #expect(workspace.deliveryHandoffBlock(for: readable) == nil)
        #expect(workspace.marksStore.entry(for: readable.id).failedWrites.isEmpty)
        #expect(workspace.marksStore.error(for: unreadable.id)?.contains(unreadable.filename) == true)
        #expect(workspace.marksStore.entry(for: unreadable.id).failedWrites[unreadable.sidecar]?.publicationUncertain == false)
        for photo in targets {
            #expect(!FileManager.default.fileExists(atPath: photo.sidecar.path))
        }
    }

    @Test func discoveryRefreshesTheTagFilterEvenWhenNoWriteIsNeeded() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, reader) = (fixture.workspace, fixture.tab, fixture.reader)
        let first = tab.captures[0]
        workspace.refreshHistory()
        await workspace.historyTask?.value
        await workspace.metadataSaves.drainWrites()
        tab.scope = .picks
        tab.enabledRatings = Set(0...5)
        try #require(workspace.canWriteMetadata(for: first, in: tab))
        workspace.setPicked(false, for: [first], in: tab, surfaceMode: .grid, clearingFolder: true)
        let batch = try await reader.batch(0)
        try #require(batch == [first])
        // A viewport read publishes a tag before the requested read returns.
        workspace.marksStore.setPortableTag(true, for: first.id)
        tab.updateVisible(marks: workspace.marksStore.displaySnapshot, ratings: workspace.ratings)
        #expect(tab.visible.isEmpty)
        #expect(!workspace.marksStore.entry(for: first.id).displayedTag)
        reader.complete(0, values: [.init(rating: nil, label: nil, tagged: false)])
        await workspace.metadataSaves.drainWrites()
        #expect(tab.visible.isEmpty)
        #expect(!workspace.marksStore.entry(for: first.id).isTagged)
        #expect(!FileManager.default.fileExists(atPath: first.sidecar.path))
    }

    @Test func firstBatchAppearsAndScansQueueOnlyCurrentUnfinishedMarks() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, reader) = (fixture.workspace, fixture.tab, fixture.reader)
        let edited = tab.captures[16]
        let saved = tab.captures[17]
        let pending = tab.captures[18]

        workspace.loadAllReviewMarks(tab)
        let sweep = try #require(tab.allRatingsTask)
        let first = try await reader.batch(0)
        reader.complete(0)
        let second = try await reader.batch(1)
        #expect(first.count == 16)
        #expect(workspace.ratings.count == 16)
        #expect(tab.visible == first)
        #expect(tab.metadataLoading)
        #expect(second.first?.id == edited.id)

        workspace.metadataSaves.advance(saved.id)
        workspace.marksStore.setRating(2, for: saved.id)
        workspace.marksStore.setLabel(KnownLabel(portable: "Amber"), for: saved.id)
        workspace.marksStore.beginWrite(pending.id)
        try Data("externally replaced".utf8).write(to: edited.sidecar, options: .atomic)
        try fixture.writePhoto(41)
        try await fixture.publishScan()
        let editedRevision = try #require(tab.byID[edited.id]?.files.first(where: { $0.kind == .xmp })?.revision)
        #expect(editedRevision != edited.files.first(where: { $0.kind == .xmp })?.revision)
        try fixture.writePhoto(42)
        try await fixture.publishScan()
        #expect(!sweep.isCancelled)
        #expect(tab.needsReviewMarkRefresh)
        #expect(tab.visible.map(\.id) == first.map(\.id))

        reader.complete(1)
        let third = try await reader.batch(2)
        #expect(third.count == 8)
        reader.complete(2)
        let recheck = try await reader.batch(3)
        #expect(recheck.map(\.id) == [edited.id, saved.id])
        #expect(recheck.first?.files.first(where: { $0.kind == .xmp })?.revision == editedRevision)
        #expect(workspace.ratings[edited.id] == nil)
        #expect(workspace.ratings[saved.id] == 2)
        #expect(workspace.reviewLabels[saved.id]?.portable == "Amber")
        #expect(workspace.ratings[pending.id] == nil)
        #expect(workspace.ratings.count == 38)

        reader.complete(3, values: [.init(rating: 1, label: "Red"), .init(rating: 2, label: "Amber")])
        let arrivals = try await reader.batch(4)
        #expect(arrivals.map(\.filename) == ["Frame_041.jpg", "Frame_042.jpg"])
        #expect(workspace.ratings[edited.id] == 1)
        #expect(workspace.reviewLabels[edited.id]?.portable == "Red")
        #expect(tab.metadataLoading)
        reader.complete(4)
        await sweep.value

        #expect(reader.batches.count == 5)
        #expect(workspace.ratings.count == 41)
        #expect(tab.visible.count == 39)
        #expect(tab.visible.suffix(2).map(\.filename) == ["Frame_041.jpg", "Frame_042.jpg"])
        #expect(!tab.visible.contains { [edited.id, saved.id, pending.id].contains($0.id) })
        #expect(!tab.metadataLoading)
        #expect(!tab.needsReviewMarkRefresh)
        #expect(tab.allRatingsTask == nil)
    }

    @Test func invalidatedAndReleasedMarksAreRetriedWithoutAnotherFolderScan() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, reader) = (fixture.workspace, fixture.tab, fixture.reader)
        let edited = tab.captures[16]
        let pending = tab.captures[17]
        workspace.loadAllReviewMarks(tab)
        let sweep = try #require(tab.allRatingsTask)
        _ = try await reader.batch(0)
        reader.complete(0)
        let reading = try await reader.batch(1)
        #expect(reading.prefix(2).map(\.id) == [edited.id, pending.id])
        workspace.metadataSaves.advance(edited.id)
        workspace.marksStore.beginWrite(pending.id)

        reader.complete(1, values: Array(repeating: ReviewMarkRead(rating: 1, label: "Red"), count: reading.count))
        _ = try await reader.batch(2)
        reader.complete(2)
        let retried = try await reader.batch(3)
        #expect(retried.map(\.id) == [edited.id])
        #expect(workspace.ratings[edited.id] == nil)
        #expect(workspace.ratings[pending.id] == nil)
        reader.complete(3)
        await sweep.value
        #expect(!tab.metadataLoading)
        #expect(tab.visible.contains(edited))
        #expect(!tab.visible.contains(pending))

        workspace.marksStore.endWrite(pending.id)
        let afterWrite = try #require(tab.allRatingsTask)
        let released = try await reader.batch(4)
        #expect(released.map(\.id) == [pending.id])
        reader.complete(4)
        await afterWrite.value
        #expect(!tab.metadataLoading)
        #expect(tab.visible.contains(pending))
        #expect(workspace.ratings[edited.id] == 5)
        #expect(workspace.ratings[pending.id] == 5)
    }

    @Test func clearingFilterCancelsQueuedWorkAndRetainsPublishedMarks() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, reader) = (fixture.workspace, fixture.tab, fixture.reader)

        workspace.loadAllReviewMarks(tab)
        let sweep = try #require(tab.allRatingsTask)
        let first = try await reader.batch(0)
        reader.complete(0)
        let second = try await reader.batch(1)
        #expect(tab.visible == first)

        try fixture.writePhoto(41)
        try await fixture.publishScan()
        #expect(tab.needsReviewMarkRefresh)
        workspace.folderTabs.activate(tab.id)
        tab.focus = nil
        workspace.clearReviewFilters(in: tab)
        #expect(sweep.isCancelled)
        #expect(!tab.metadataLoading)
        #expect(!tab.needsReviewMarkRefresh)
        #expect(tab.allRatingsTask == nil)
        #expect(tab.visible.count == 41)
        reader.complete(1)
        await sweep.value
        #expect(reader.batches.count == 2)
        #expect(first.allSatisfy { workspace.ratings[$0.id] == 5 })
        #expect(second.allSatisfy { workspace.ratings[$0.id] == nil })
    }

    @Test func overlappingTabsFinishTheirProjectionWhenAnotherTabFillsTheCache() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, original, reader) = (fixture.workspace, fixture.tab, fixture.reader)
        let aliasURL = PhotoLibrary.caseSensitiveNames(at: fixture.photos) ? fixture.photos :
            fixture.photos.deletingLastPathComponent().appending(path: "photos", directoryHint: .isDirectory)
        let captures = try await fixture.scan(aliasURL).captures
        try #require(captures.map(\.id) == original.captures.map(\.id))
        let target = try #require(captures.last)
        let alias = fixture.restoredTab(for: aliasURL, captures: captures, target: target)
        defer { workspace.close(alias) }

        workspace.loadAllReviewMarks(original)
        let originalSweep = try #require(original.allRatingsTask)
        let originalFirstBatch = try await reader.batch(0)
        workspace.loadAllReviewMarks(alias)
        let aliasSweep = try #require(alias.allRatingsTask)
        let aliasFirstBatch = try await reader.batch(1)
        #expect(aliasFirstBatch.map(\.id) == originalFirstBatch.map(\.id))

        reader.complete(0)
        _ = try await reader.batch(2)
        reader.complete(2)
        _ = try await reader.batch(3)
        reader.complete(3)
        await originalSweep.value
        #expect(original.visible.count == 40)
        #expect(alias.visible.isEmpty)
        #expect(alias.isRestoringReviewPosition)
        reader.complete(1)
        await aliasSweep.value

        #expect(alias.visible == captures)
        #expect(alias.focus == target.id)
        #expect(!alias.isRestoringReviewPosition)
        #expect(!alias.metadataLoading)
        #expect(reader.batches.count == 4)
    }

    @Test(arguments: [false, true])
    func interruptingSavedPositionPicksAnEligibleFocusAfterTheFirstPublication(usesFind: Bool) async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, reader) = (fixture.workspace, fixture.reader)
        let captures = fixture.tab.captures
        let target = try #require(captures.last)
        let restored = fixture.restoredTab(for: fixture.photos, captures: captures, target: target)
        defer { workspace.close(restored) }

        workspace.loadAllReviewMarks(restored)
        _ = try await reader.batch(0)
        reader.complete(0)
        _ = try await reader.batch(1)
        #expect(restored.visible.count == 16)
        #expect(restored.focus == nil)
        #expect(restored.isRestoringReviewPosition)

        workspace.folderTabs.activate(restored.id)
        if usesFind {
            workspace.setFilenameQuery("Frame_010", in: restored)
            #expect(restored.focus == captures[9].id)
        } else {
            workspace.clearReviewFilters(in: restored)
            #expect(restored.focus == captures[0].id)
        }
        #expect(!restored.isRestoringReviewPosition)
        #expect(restored.focused == restored.visible.first)
    }

    @MainActor
    private struct Fixture {
        let root = testTemporaryDirectory.appending(path: "frame-review-mark-sweep-" + UUID().uuidString)
        let photos: URL
        let workspace: Workspace
        let tab: ReviewTab
        let reader: Reader
        let scans = ScanFeed()

        init() async throws {
            photos = root.appending(path: "Photos", directoryHint: .isDirectory)
            let reader = Reader()
            self.reader = reader
            try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
            do {
                workspace = testWorkspace(supportDirectory: root.appending(path: "Support", directoryHint: .isDirectory),
                                      folderScanner: scans.stream, readReviewMarkBatch: { try await reader.read($0) })
                tab = ReviewTab(lease: FolderLease(photos))
                workspace.folderTabs.append(tab)
                for index in 1...40 { try writePhoto(index) }
                try await publishScan()
                tab.enabledRatings = Set(4...5)
                tab.updateVisible(marks: workspace.marksStore.localSnapshot, ratings: workspace.ratings)
                #expect(tab.visible.isEmpty)
            } catch {
                try? FileManager.default.removeItem(at: root)
                throw error
            }
        }

        func writePhoto(_ index: Int) throws {
            let name = String(format: "Frame_%03d.jpg", index)
            try Data([0]).write(to: photos.appending(path: name))
        }

        func restoredTab(for url: URL, captures: [PhotoCapture], target: PhotoCapture) -> ReviewTab {
            let session = SavedReviewSession(folderPath: url.path, scope: .all, sort: .filename, reverse: false,
                                             enabledRatings: Set(4...5), enabledColors: ReviewTab.allColors, query: "",
                                             position: ReviewPosition(captureID: target.id, index: captures.count - 1),
                                             selectedIDs: nil)
            let restored = ReviewTab(lease: FolderLease(url), session: session)
            workspace.folderTabs.append(restored)
            restored.replaceCaptures(captures, complete: true, marks: [:], ratings: [:])
            restored.isLoading = false
            return restored
        }

        func publishScan() async throws {
            scans.snapshot = try await scan(photos)
            workspace.scan(tab)
            await tab.scanTask?.value
        }

        func scan(_ url: URL) async throws -> FolderScan {
            var completed: FolderScan?
            for try await snapshot in PhotoLibrary.scan(url) where snapshot.isComplete {
                completed = snapshot
                break
            }
            return try #require(completed, "The fixture folder did not return a complete scan")
        }

        func close() {
            workspace.close(tab)
            reader.finish()
            try? FileManager.default.removeItem(at: root)
        }
    }

    private final class ScanFeed {
        var snapshot: FolderScan?

        func stream(_: URL, _: [PhotoCapture]?, _: (@Sendable (FolderScanMilestone) -> Void)?)
            -> AsyncThrowingStream<FolderScan, any Error>
        {
            AsyncThrowingStream { continuation in
                if let snapshot { continuation.yield(snapshot) }
                continuation.finish()
            }
        }
    }

    @MainActor
    private final class Reader {
        private(set) var batches: [[PhotoCapture]] = []
        private var continuations: [Int: CheckedContinuation<[ReviewMarkRead?], Never>] = [:]

        func read(_ captures: [PhotoCapture]) async throws -> [ReviewMarkRead?] {
            let index = batches.count
            batches.append(captures)
            return await withCheckedContinuation { continuations[index] = $0 }
        }

        func batch(_ index: Int) async throws -> [PhotoCapture] {
            let deadline = ContinuousClock.now + .seconds(4)
            while batches.count <= index, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(2))
            }
            try #require(batches.indices.contains(index), "Expected metadata read batch \(index + 1)")
            return batches[index]
        }

        func complete(_ index: Int, values: [ReviewMarkRead?]? = nil) {
            let values = values ?? Array<ReviewMarkRead?>(repeating: ReviewMarkRead(rating: 5, label: "Blue"),
                                                         count: batches[index].count)
            continuations.removeValue(forKey: index)?.resume(returning: values)
        }

        func finish() {
            for continuation in continuations.values { continuation.resume(returning: []) }
            continuations.removeAll()
        }
    }
}
