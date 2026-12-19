import Foundation
@testable import FrameReviewApp
@testable import FrameReviewCore
import os
import Testing

@MainActor
struct PhotoTrashSerializationTests {
    @Test func trashConfirmationOnlyAddsDetailsWhenThereAreCompanions() async throws {
        let fixture = try TrashFixture(names: ["A.JPG", "B.JPG", "Pair.NEF", "Pair.JPG"])
        defer { fixture.remove() }
        let (workspace, tab) = await fixture.open()
        defer { workspace.close(tab) }
        let singles = tab.captures.filter { $0.files.count == 1 }
        let pair = try #require(tab.captures.first { $0.isPair })
        try #require(singles.count == 2)
        func details(_ selection: [PhotoCapture]) throws -> String? {
            workspace.requestPhotoTrash(selection, in: tab, window: .contactSheet)
            defer { workspace.photoTrashRequest = nil }
            return try #require(workspace.photoTrashRequest).details
        }
        #expect(try details([singles[0]]) == nil)
        #expect(try details(singles) == nil)
        let files = try #require(try details([pair]))
        #expect(files.contains("Pair.NEF") && files.contains("Pair.JPG"))
        #expect(try details(singles + [pair])?.contains("1 companion file") == true)
    }

    @Test func trashCannotStartWhileSamePhotoMetadataReplayIsRunning() async throws {
        let gate = PublishGate()
        let fixture = try TrashFixture(names: ["A.JPG", "B.JPG"], metadataWriter: XMPStore(beforePublish: gate.pause))
        defer {
            gate.resumeAll()
            fixture.remove()
        }
        let (workspace, tab) = await fixture.open()
        defer { workspace.close(tab) }
        let a = try #require(tab.captures.first { $0.filename == "A.JPG" })
        tab.choose(a.id, extending: false, toggling: false)

        workspace.preferences.metadataWriteMode = .sidecar
        let rateTask = try #require(workspace.rate(4, surfaceMode: .grid))
        await rateTask.value
        try #require(workspace.reviewUndoHistory.next(.undo) != nil)

        gate.arm(pauses: 1)
        workspace.runReviewHistory(.undo)
        try await gate.waitUntilEntered()

        #expect(workspace.reviewHistoryBlocksWrites(to: a.id))
        #expect(!workspace.canMovePhotosToTrash([a], in: tab))
        workspace.requestPhotoTrash([a], in: tab, window: .contactSheet)
        #expect(workspace.photoTrashRequest == nil)

        gate.resumeAll()
        await workspace.reviewUndoTask?.value
        #expect(!workspace.reviewHistoryBlocksWrites(to: a.id))
        #expect(workspace.canMovePhotosToTrash([a], in: tab))
    }

    @Test func heldTrashBlocksSamePhotoMetadataAndTagUndoWhileDisjointEditsProceed() async throws {
        let fixture = try TrashFixture(names: ["A.JPG", "B.JPG"])
        defer { fixture.remove() }
        let (workspace, tab) = await fixture.open()
        defer { workspace.close(tab) }
        let a = try #require(tab.captures.first { $0.filename == "A.JPG" })
        let b = try #require(tab.captures.first { $0.filename == "B.JPG" })

        workspace.preferences.metadataWriteMode = .sidecar
        tab.choose(a.id, extending: false, toggling: false)
        let rateTask = try #require(workspace.rate(3, surfaceMode: .grid))
        await rateTask.value
        await tab.scanTask?.value
        workspace.setPickedForSelection(true, surfaceMode: .grid)
        await workspace.metadataSaves.drainWrites()
        let settledA = try #require(tab.byID[a.id])
        try #require(workspace.reviewUndoHistory.next(.undo)?.name.contains("tag") == true)

        let prepGate = AsyncTrashGate()
        defer { prepGate.release() }
        workspace.metadataSaves.writes[settledA.id] = Task { await prepGate.wait() }

        workspace.requestPhotoTrash([settledA], in: tab, window: .contactSheet)
        let request = try #require(workspace.photoTrashRequest)
        let trashGate = AsyncTrashGate()
        defer { trashGate.release() }

        workspace.confirmPhotoTrash(request) { captures, _, _ in
            await trashGate.wait()
            for file in captures.flatMap(\.files) {
                try? FileManager.default.removeItem(at: file.url)
            }
            return PhotoTrashResult(movedFileCount: captures.flatMap(\.files).count, failure: nil)
        }

        // Phase 1: held in awaitMetadataForDelivery under pendingTrashCaptureIDs.
        #expect(workspace.pendingTrashCaptureIDs.contains(settledA.id))
        #expect(workspace.trashingPhotoIDs.isEmpty)
        workspace.runReviewHistory(.undo)
        #expect(workspace.reviewUndoTask == nil)
        #expect(workspace.reviewStatusMessage.text == "Wait for Move to Trash to finish.")
        #expect(workspace.marksStore.entry(for: settledA.id).isTagged)
        #expect(workspace.editableInspectorCapture(settledA, in: tab) == nil)

        // Phase 2: release metadata preparation gate and enter active Trash execution (trashingPhotoIDs).
        prepGate.release()
        workspace.metadataSaves.writes.removeValue(forKey: settledA.id)
        try await trashGate.waitUntilEntered()
        #expect(workspace.trashingPhotoIDs.contains(settledA.id))
        workspace.runReviewHistory(.undo)
        #expect(workspace.reviewUndoTask == nil)
        #expect(workspace.reviewStatusMessage.text == "Wait for Move to Trash to finish.")

        // Disjoint tag mark + inspector edit + autosave on B proceed while A is actively trashing.
        tab.choose(b.id, extending: false, toggling: false)
        workspace.setPickedForSelection(true, surfaceMode: .grid)
        #expect(workspace.marksStore.entry(for: b.id).isTagged)
        await workspace.metadataSaves.drainWrites()
        let currentB = try #require(tab.byID[b.id])
        workspace.loadFocusedMetadata()
        await workspace.focusedMetadataTask?.value
        #expect(workspace.editableInspectorCapture(currentB, in: tab) != nil)
        workspace.updateInspectorMetadata(currentB, in: tab, surfaceMode: .grid) { $0.caption = "Disjoint B caption" }
        #expect(workspace.drafts[b.id]?.value.caption == "Disjoint B caption")
        try await workspace.flushMetadataAutosaves(for: [currentB])
        #expect(try await workspace.metadata.read(b.sidecar).metadata.caption == "Disjoint B caption")

        trashGate.release()
        await workspace.dropTransferTask?.value
        #expect(workspace.pendingTrashCaptureIDs.isEmpty)
        #expect(workspace.trashingPhotoIDs.isEmpty)
        #expect(workspace.displayedJobStatus?.phase == .done)
    }

    @Test func partialCompanionFailureReportsCountSurvivingPathAndRecoversReservations() async throws {
        let fixture = try TrashFixture(names: ["Pair.NEF", "Pair.JPG"])
        defer { fixture.remove() }
        let (workspace, tab) = await fixture.open()
        defer { workspace.close(tab) }
        let pair = try #require(tab.captures.first)
        let raw = fixture.photos.appending(path: "Pair.NEF")
        let jpeg = fixture.photos.appending(path: "Pair.JPG")

        tab.choose(pair.id, extending: false, toggling: false)
        workspace.setPickedForSelection(true, surfaceMode: .grid)
        await workspace.metadataSaves.drainWrites()
        let tagged = try #require(tab.byID[pair.id])
        workspace.requestPhotoTrash([tagged], in: tab, window: .contactSheet)
        let request = try #require(workspace.photoTrashRequest)
        workspace.confirmPhotoTrash(request) { _, _, _ in
            try FileManager.default.removeItem(at: raw)
            return PhotoTrashResult(
                movedFileCount: 1,
                failure: "Couldn’t move \(jpeg.path) to the Trash."
            )
        }
        await workspace.dropTransferTask?.value
        await tab.scanTask?.value

        #expect(!FileManager.default.fileExists(atPath: raw.path))
        #expect(FileManager.default.fileExists(atPath: jpeg.path))
        let outcome = try #require(workspace.displayedJobStatus)
        #expect(outcome.phase == .failed)
        #expect(outcome.message?.contains("Moved 1 of 3 files to the Trash.") == true)
        #expect(outcome.message?.contains(jpeg.path) == true)
        #expect(workspace.pendingTrashCaptureIDs.isEmpty)
        #expect(workspace.trashingPhotoIDs.isEmpty)

        let survivor = try #require(tab.captures.first)
        #expect(survivor.filename == "Pair.JPG")
        #expect(workspace.marksStore.entry(for: survivor.id).isTagged)
        #expect(workspace.canMovePhotosToTrash([survivor], in: tab))
    }

    @Test func undoAndRedoTrashRestoreOnlyTheLocalMarksThatMoved() async throws {
        let fixture = try TrashFixture(names: ["Marked.JPG", "Other.JPG"])
        defer { fixture.remove() }
        let (workspace, tab) = await fixture.open()
        let marked = try #require(tab.captures.first { $0.filename == "Marked.JPG" })
        let other = try #require(tab.captures.first { $0.filename == "Other.JPG" })
        let mark = LocalMark(picked: true, label: .green)
        workspace.marksStore.setLocalMark(mark, for: marked.id)
        workspace.requestPhotoTrash([marked], in: tab, window: .contactSheet)
        workspace.confirmPhotoTrash(try #require(workspace.photoTrashRequest))
        await workspace.dropTransferTask?.value
        await tab.scanTask?.value
        #expect(workspace.marksStore.entry(for: marked.id).localMark == nil)
        workspace.marksStore.setLocalMark(LocalMark(label: .blue), for: other.id)
        for direction in [ReviewHistoryDirection.undo, .redo, .undo] {
            workspace.runReviewHistory(direction)
            await workspace.reviewUndoTask?.value
            await tab.scanTask?.value
            #expect(FileManager.default.fileExists(atPath: marked.primary.url.path) == (direction == .undo))
            #expect(workspace.marksStore.entry(for: marked.id).localMark == (direction == .undo ? mark : nil))
            #expect(workspace.marksStore.entry(for: other.id).localMark?.label == .blue)
        }
    }

    @Test func replacementAtTrashedPathStartsUntagged() async throws {
        let fixture = try TrashFixture(names: ["DSC0001.JPG"])
        defer { fixture.remove() }
        let (workspace, tab) = await fixture.open()
        let selected = try #require(tab.captures.first)
        tab.choose(selected.id, extending: false, toggling: false)
        workspace.setPickedForSelection(true, surfaceMode: .grid)
        await workspace.metadataSaves.drainWrites()
        try #require(workspace.marksStore.entry(for: selected.id).isTagged)
        let tagged = try #require(tab.byID[selected.id])
        workspace.requestPhotoTrash([tagged], in: tab, window: .contactSheet)
        let request = try #require(workspace.photoTrashRequest)
        let discarded = fixture.root.appending(path: "Discarded.JPG")
        workspace.confirmPhotoTrash(request) { captures, _, _ in
            try FileManager.default.moveItem(at: captures[0].primary.url, to: discarded)
            try FileManager.default.removeItem(at: captures[0].sidecar)
            return PhotoTrashResult(movedFileCount: 2, failure: nil)
        }
        await workspace.dropTransferTask?.value
        await tab.scanTask?.value
        try #require(workspace.displayedJobStatus?.phase == .done)
        try #require(tab.captures.isEmpty)
        try Data("unreviewed replacement".utf8).write(to: selected.primary.url, options: .atomic)
        workspace.scan(tab)
        await tab.scanTask?.value
        let replacement = try #require(tab.captures.first)
        try #require(replacement != selected)
        tab.scope = .picks
        workspace.changeFilters()
        #expect(!workspace.marksStore.entry(for: replacement.id).isTagged)
        #expect(tab.visible.isEmpty)
    }

    private final class PublishGate: @unchecked Sendable {
        private let state = OSAllocatedUnfairLock<(armCount: Int, calls: Int)>(initialState: (0, 0))
        private let semaphore = DispatchSemaphore(value: 0)

        func arm(pauses: Int) {
            state.withLock {
                $0.armCount = pauses
                $0.calls = 0
            }
        }

        @Sendable func pause() throws {
            let shouldWait = state.withLock { value -> Bool in
                guard value.armCount > 0 else { return false }
                value.calls += 1
                return value.calls <= value.armCount
            }
            if shouldWait, semaphore.wait(timeout: .now() + .seconds(10)) != .success {
                throw CocoaError(.userCancelled)
            }
        }

        func waitUntilEntered() async throws {
            for _ in 0..<200 {
                if state.withLock({ $0.calls > 0 }) { return }
                try await Task.sleep(for: .milliseconds(5))
            }
            Issue.record("Timed out waiting for publish gate.")
        }

        func resumeAll() {
            state.withLock { $0.armCount = 0 }
            semaphore.signal()
            semaphore.signal()
        }
    }

    @MainActor
    private final class AsyncTrashGate {
        private var continuation: CheckedContinuation<Void, Never>?
        private(set) var released = false

        func wait() async {
            if released { return }
            await withCheckedContinuation { continuation = $0 }
        }

        func waitUntilEntered() async throws {
            for _ in 0..<200 where continuation == nil {
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(continuation != nil)
        }

        func release() {
            released = true
            continuation?.resume()
            continuation = nil
        }
    }

    @MainActor
    private struct TrashFixture {
        let root: URL
        let photos: URL
        let defaultsSuite: String
        let workspace: Workspace

        init(names: [String], metadataWriter: XMPStore = XMPStore()) throws {
            root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appending(path: UUID().uuidString, directoryHint: .isDirectory)
            photos = root.appending(path: "Photos", directoryHint: .isDirectory)
            defaultsSuite = "FrameReviewTrashTests." + root.lastPathComponent
            try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
            for name in names {
                try Data(name.utf8).write(to: photos.appending(path: name))
            }
            let defaults = try #require(UserDefaults(suiteName: defaultsSuite))
            workspace = testWorkspace(
                supportDirectory: root.appending(path: "Support"),
                folderAccess: FolderAccess(defaults: defaults),
                metadataWriter: metadataWriter
            )
            workspace.preferences.metadataWriteMode = .sidecar
            workspace.preferences.metadataReadOrder = .sidecarRAWJPEG
        }

        func open() async -> (Workspace, ReviewTab) {
            let tab = ReviewTab(lease: FolderLease(photos))
            workspace.folderTabs.append(tab)
            workspace.folderTabs.activate(tab.id)
            workspace.refreshHistory()
            await workspace.historyTask?.value
            workspace.scan(tab)
            await tab.scanTask?.value
            return (workspace, tab)
        }

        func remove() {
            if let tab = workspace.activeTab { workspace.close(tab) }
            UserDefaults(suiteName: defaultsSuite)?.removePersistentDomain(forName: defaultsSuite)
            try? FileManager.default.removeItem(at: root)
        }
    }
}
