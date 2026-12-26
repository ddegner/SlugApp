import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

@MainActor
struct ReviewSessionTests {
    @Test func restoresFolderFiltersAndFocusWithoutRestoringAnOrdinaryBatchOrPreview() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let support = root.appending(path: "Support", directoryHint: .isDirectory)
        let photos = try makePhotos(["Keep A.jpg", "Keep B.jpg", "Other.jpg"], in: root)
        let captures = try #require(try await scan(photos).last).captures
        let initial = testWorkspace(supportDirectory: support)
        for capture in captures {
            let snapshot = try await initial.metadata.read(capture.sidecar)
            _ = try await initial.metadata.apply(
                XMPPatch(rating: .set(capture.filename == "Other.jpg" ? 2 : 5)),
                to: capture.sidecar, expected: snapshot.version, sourceFiles: [capture.primary]
            )
            initial.marksStore.setLocalMark(LocalMark(picked: true, label: .amber), for: capture.id)
        }
        initial.saveWorkspace()
        await initial.writeTask?.value

        let original = try open(photos, in: initial)
        await original.scanTask?.value
        original.sort = .rating
        original.reverse = true
        original.scope = .picks
        original.enabledRatings = Set(4...5)
        original.enabledColors = [.amber]
        original.showsFilenameFind = true
        initial.setFilenameQuery("Keep", in: original)
        initial.changeFilters()
        await original.allRatingsTask?.value
        let target = try #require(original.visible.first { $0.filename == "Keep A.jpg" })
        initial.select(target.id)
        #expect(original.selection == [target.id])
        original.mode = .preview
        await initial.flushReviewSessions()?.value
        initial.close(original)

        let reopened = testWorkspace(supportDirectory: support)
        let restored = try open(photos, in: reopened)
        defer { reopened.close(restored) }
        #expect(restored.sort == .rating)
        #expect(restored.reverse)
        #expect(restored.scope == .picks)
        #expect(restored.enabledRatings == Set(4...5))
        #expect(restored.enabledColors == [.amber])
        #expect(restored.filenameQuery == "Keep")
        #expect(restored.showsFilenameFind)
        await restored.scanTask?.value
        await restored.allRatingsTask?.value
        await reopened.focusedMetadataTask?.value
        #expect(restored.visible.map(\.filename) == ["Keep B.jpg", "Keep A.jpg"])
        #expect(restored.focused?.id == target.id)
        #expect(restored.selection.isEmpty)
        #expect(restored.mode == .grid)
        #expect(reopened.drafts[target.id]?.value.rating == 5)

        let anotherFolder = try makePhotos(["Other.jpg"], in: root, name: "Another")
        let another = try open(anotherFolder, in: reopened)
        defer { reopened.close(another) }
        await another.scanTask?.value
        #expect(another.sort == .filename)
        #expect(another.scope == .all)
        #expect(!another.reverse)
        #expect(another.enabledRatings == ReviewTab.allRatings)
        #expect(another.enabledColors == ReviewTab.allColors)
        #expect(another.filenameQuery.isEmpty)
    }

    @Test func selectedScopeKeepsItsMembershipAfterClosingAndReopening() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let support = root.appending(path: "Support", directoryHint: .isDirectory)
        let photos = try makePhotos(["A.jpg", "B.jpg", "C.jpg"], in: root)
        let initial = testWorkspace(supportDirectory: support)
        let original = try open(photos, in: initial)
        await original.scanTask?.value
        let first = try #require(original.captures.first)
        let last = try #require(original.captures.last)
        original.selection = [first.id, last.id]
        original.focus = last.id
        original.scope = .selected
        initial.changeFilters()
        initial.close(original)
        await initial.flushReviewSessions()?.value

        let reopened = testWorkspace(supportDirectory: support)
        let restored = try open(photos, in: reopened)
        defer { reopened.close(restored) }
        await restored.scanTask?.value
        #expect(restored.scope == .selected)
        #expect(restored.visible.map(\.filename) == ["A.jpg", "C.jpg"])
        #expect(restored.selection == [first.id, last.id])
        #expect(restored.focused?.id == last.id)
    }

    enum SiblingChange: CaseIterable { case rawArrives, rawLeaves, replaced, replacedWithoutSibling }
    enum ReviewSource: CaseIterable { case live, browser, session }

    @Test(arguments: SiblingChange.allCases, ReviewSource.allCases)
    func reviewFollowsTheSameImageAcrossScans(_ change: SiblingChange, source: ReviewSource) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let support = root.appending(path: "Support", directoryHint: .isDirectory)
        let name = change == .rawLeaves ? "Frame.jpg" : "Frame.tif"
        let photos = try makePhotos(["A.jpg", name], in: root)
        let raw = photos.appending(path: "Frame.NEF")
        let initial = testWorkspace(supportDirectory: support)
        if change == .rawLeaves {
            try Data([1]).write(to: raw)
            let sidecar = photos.appending(path: name + ".xmp")
            let before = try await initial.metadata.read(sidecar)
            _ = try await initial.metadata.apply(XMPPatch(rating: .set(3)), to: sidecar, expected: before.version)
        }
        let original = try open(photos, in: initial)
        await original.scanTask?.value
        original.watcher?.cancel()
        let image = try #require(original.captures.first { $0.filename == name })
        original.choose(image.id, extending: false, toggling: false)
        original.reference = image.id
        if source == .session { original.scope = .selected }
        if source != .live {
            initial.releaseFolderBrowserContext(original, clearsBrowserLocation: false)
            await initial.flushReviewSessions()?.value
        }

        if change == .rawLeaves {
            try FileManager.default.removeItem(at: raw)
        } else if change != .replacedWithoutSibling {
            try Data([1]).write(to: raw)
        }
        let replacement = change == .replaced || change == .replacedWithoutSibling
        if replacement { try Data([9, 9]).write(to: image.primary.url, options: .atomic) }
        let reopened = source == .session ? testWorkspace(supportDirectory: support) : initial
        let restored: ReviewTab
        if source == .live {
            restored = original
            reopened.scan(restored)
        } else {
            try #require((reopened.browser.snapshot(for: photos) != nil) == (source == .browser))
            restored = try open(photos, in: reopened)
        }
        defer { reopened.close(restored) }
        while let scan = restored.scanTask { await scan.value }
        let current = try #require(restored.captures.first { $0.filename == name })
        try #require((current.id == image.id) == (change == .replacedWithoutSibling))
        if replacement {
            #expect(restored.selection.isEmpty)
            #expect(restored.reference == nil)
            #expect(restored.anchor == nil)
        } else {
            #expect(restored.selection == [current.id])
            #expect(restored.pinned == current)
            #expect(restored.focused == current)
            if source == .session { #expect(restored.visible == [current]) }
            else { #expect(restored.anchor == current.id) }
        }
    }

    @Test func restoresFilenameFindFromASessionWithTheLegacyMetadataOption() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let support = root.appending(path: "Support", directoryHint: .isDirectory)
        let photos = try makePhotos(["A.jpg", "Jetty.jpg"], in: root)
        let lease = FolderLease(photos)
        let captures = try #require(try await scan(photos).last).captures
        let captionMatch = try #require(captures.first { $0.filename == "A.jpg" })
        let nameMatch = try #require(captures.first { $0.filename == "Jetty.jpg" })
        let metadata = XMPStore()
        let baseline = try await metadata.read(captionMatch.sidecar)
        _ = try await metadata.apply(
            XMPPatch(caption: .set("Jetty at sunset")), to: captionMatch.sidecar,
            expected: baseline.version, sourceFiles: [captionMatch.primary]
        )
        let session = SavedReviewSession(
            folderPath: lease.url.path, scope: .all, sort: .filename, reverse: false,
            enabledRatings: ReviewTab.allRatings, enabledColors: ReviewTab.allColors, query: "Jetty",
            position: ReviewPosition(captureID: nameMatch.id, index: 0), selectedIDs: nil,
            findSelectsMatches: true
        )
        let encoded = try JSONEncoder().encode(session)
        var legacy = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacy["findIncludesMetadata"] = true
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: [legacy]).write(to: support.appending(path: "ReviewSessions.json"))

        let reopened = testWorkspace(supportDirectory: support)
        reopened.addTab(lease)
        let restored = try #require(reopened.activeTab)
        defer { reopened.close(restored) }
        await restored.scanTask?.value
        #expect(restored.filenameQuery == "Jetty")
        #expect(restored.showsFilenameFind)
        #expect(restored.visible.map(\.filename) == ["Jetty.jpg"])
        #expect(reopened.currentSelection.isEmpty)
        #expect(restored.filenameFindStatus == "1 photo found")
        #expect(restored.focused?.id == nameMatch.id)
        #expect(restored.anchor == nil)
        let saved = try JSONEncoder().encode(restored.reviewSession)
        let savedValues = try #require(try JSONSerialization.jsonObject(with: saved) as? [String: Any])
        #expect(savedValues["findIncludesMetadata"] == nil)
    }

    @Test(arguments: [false, true])
    func restoresALateFocusUnlessThePhotographerNavigatesFirst(_ navigates: Bool) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let support = root.appending(path: "Support", directoryHint: .isDirectory)
        let names = (1...72).map { String(format: "Frame_%03d.jpg", $0) }
        let photos = try makePhotos(names, in: root)
        let initial = testWorkspace(supportDirectory: support)
        let original = try open(photos, in: initial)
        await original.scanTask?.value
        let last = try #require(original.captures.last)
        initial.select(last.id)
        await initial.flushReviewSessions()?.value
        initial.close(original)

        let batches = try await scan(photos)
        let first = try #require(batches.first { !$0.isComplete })
        let final = try #require(batches.last)
        let feed = ScanFeed()
        let reopened = testWorkspace(supportDirectory: support, folderScanner: feed.scan)
        let restored = try open(photos, in: reopened)
        defer { reopened.close(restored) }
        try #require(await eventually { feed.continuation != nil })
        let continuation = try #require(feed.continuation)
        continuation.yield(first)
        try #require(await eventually { !restored.visible.isEmpty })
        #expect(restored.isLoading)
        #expect(restored.visible.count == first.captures.count)
        #expect(!restored.visible.contains { $0.id == last.id })
        #expect(restored.focused == nil)
        #expect(reopened.focusedMetadataTask == nil)
        let chosen = first.captures[4]
        if navigates { reopened.select(chosen.id) }
        continuation.yield(final)
        continuation.finish()
        await restored.scanTask?.value
        #expect(!restored.isLoading)
        #expect(restored.focused?.id == (navigates ? chosen.id : last.id))
    }

    @Test func reverseOrderRestoresFocusAfterTheFinalProjection() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let support = root.appending(path: "Support", directoryHint: .isDirectory)
        let names = (1...72).map { String(format: "Frame_%03d.jpg", $0) }
        let photos = try makePhotos(names, in: root)
        let initial = testWorkspace(supportDirectory: support)
        let original = try open(photos, in: initial)
        await original.scanTask?.value
        let target = try #require(original.visible.first)
        original.reverse = true
        initial.changeFilters()
        initial.select(target.id)
        await initial.flushReviewSessions()?.value
        initial.close(original)

        let batches = try await scan(photos)
        let first = try #require(batches.first { !$0.isComplete })
        let final = try #require(batches.last)
        let feed = ScanFeed()
        let reopened = testWorkspace(supportDirectory: support, folderScanner: feed.scan)
        let restored = try open(photos, in: reopened)
        defer { reopened.close(restored) }
        try #require(await eventually { feed.continuation != nil })
        let continuation = try #require(feed.continuation)
        continuation.yield(first)
        try #require(await eventually { !restored.visible.isEmpty })
        #expect(restored.visible.last?.id == target.id)
        #expect(restored.visible.count == first.captures.count)
        #expect(restored.focused == nil)

        continuation.yield(final)
        continuation.finish()
        await restored.scanTask?.value
        #expect(restored.focused?.id == target.id)
        #expect(restored.position[target.id] == final.captures.count - 1)
    }

    @Test func aRemovedFocusedCaptureFallsBackNearItsSavedIndex() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let support = root.appending(path: "Support", directoryHint: .isDirectory)
        let photos = try makePhotos(["A.jpg", "B.jpg", "C.jpg", "D.jpg"], in: root)
        let initial = testWorkspace(supportDirectory: support)
        let original = try open(photos, in: initial)
        await original.scanTask?.value
        let removed = try #require(original.visible.first { $0.filename == "B.jpg" })
        initial.select(removed.id)
        await initial.flushReviewSessions()?.value
        initial.close(original)
        try FileManager.default.removeItem(at: removed.primary.url)

        let reopened = testWorkspace(supportDirectory: support)
        let restored = try open(photos, in: reopened)
        defer { reopened.close(restored) }
        await restored.scanTask?.value
        #expect(restored.focused?.filename == "C.jpg")
        #expect(restored.selection.isEmpty)
    }

    @Test func ordinaryNavigationCheckpointsTheLatestFocusWithoutClosing() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let support = root.appending(path: "Support", directoryHint: .isDirectory)
        let photos = try makePhotos(["A.jpg", "B.jpg", "C.jpg"], in: root)
        let workspace = testWorkspace(supportDirectory: support)
        let tab = try open(photos, in: workspace)
        defer { workspace.close(tab) }
        await tab.scanTask?.value
        let first = try #require(tab.visible.first)
        let target = try #require(tab.visible.last)
        workspace.select(first.id)
        workspace.moveFocus(by: 1)
        workspace.moveFocus(by: 1)
        try #require(tab.focused?.id == target.id)

        let sessionFile = support.appending(path: "ReviewSessions.json")
        let folderPath = tab.lease.url.path
        let checkpointed = await eventually {
            guard let data = try? Data(contentsOf: sessionFile),
                  let sessions = try? JSONDecoder().decode([SavedReviewSession].self, from: data)
            else { return false }
            return sessions.first(where: { $0.folderPath == folderPath })?.position?.captureID == target.id
        }
        #expect(checkpointed)
    }

    @Test func observationIncludesChangesInTheSameTurnAsRegistration() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let support = root.appending(path: "Support", directoryHint: .isDirectory)
        let photos = try makePhotos(["First.jpg"], in: root)
        let workspace = testWorkspace(supportDirectory: support)
        let tabs = FolderTabsStore()
        let tab = ReviewTab(lease: FolderLease(photos))
        tabs.append(tab)
        let sessions = ReviewSessionStore(restored: [], folderTabs: tabs, persistence: workspace.store)
        sessions.observe(tab)
        tab.filenameQuery = "First"

        let file = support.appending(path: "ReviewSessions.json")
        let checkpointed = await eventually {
            guard let data = try? Data(contentsOf: file),
                  let saved = try? JSONDecoder().decode([SavedReviewSession].self, from: data) else { return false }
            return saved.first?.query == "First"
        }
        #expect(checkpointed)
        let reopened = FolderLease(photos)
        #expect(sessions.session(for: reopened)?.query == "First")
    }

    @Test func closingDuringAQueuedWriteSavesTheLatestSessionAndSkipsProvisionalTabs() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let support = root.appending(path: "Support", directoryHint: .isDirectory)
        let workspace = testWorkspace(supportDirectory: support)
        let tab = ReviewTab(lease: FolderLease(try makePhotos(["A.jpg"], in: root)))
        let provisional = ReviewTab(lease: FolderLease(try makePhotos([], in: root, name: "Ingest")))
        provisional.isProvisionalIngestTab = true
        workspace.folderTabs.append(tab)
        workspace.folderTabs.append(provisional)
        tab.filenameQuery = "Before"
        let before = tab.reviewSession
        #expect(workspace.flushReviewSessions() != nil)
        tab.filenameQuery = "After"
        let after = tab.reviewSession
        workspace.close(tab)
        let write = try #require(workspace.flushReviewSessions())
        await write.value
        #expect(workspace.flushReviewSessions() == nil)

        let file = WorkspaceStateFile(url: support.appending(path: "ReviewSessions.json"), name: "folder review sessions")
        let saved = try JSONDecoder().decode([SavedReviewSession].self, from: Data(contentsOf: file.url))
        let backup = try JSONDecoder().decode([SavedReviewSession].self, from: Data(contentsOf: file.backupURL))
        #expect(saved == [after])
        #expect(backup == [before])
    }

    @Test func quitFlushIncludesAMarkWriteWhenTheSessionHasNotChanged() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let support = root.appending(path: "Support", directoryHint: .isDirectory)
        let photos = try makePhotos(["A.jpg"], in: root)
        let workspace = testWorkspace(supportDirectory: support)
        workspace.transferWorkflow.reservations = [:]
        workspace.preferences.metadataWriteMode = .sidecar
        workspace.preferences.metadataReadOrder = .sidecarRAWJPEG
        let tab = try open(photos, in: workspace)
        defer { workspace.close(tab) }
        await tab.scanTask?.value
        let target = try #require(tab.focused)
        workspace.select(target.id, surfaceMode: .grid)
        await workspace.flushReviewSessions()?.value

        workspace.toggleReviewTag(surfaceMode: .grid)
        #expect(workspace.flushReviewSessions() == nil)
        let writes = try #require(workspace.flushPendingSaves())
        #expect(await writes.value)

        #expect(try await workspace.metadata.read(target.sidecar).metadata.iptc[.photoMechanicTag] == .text("True"))
    }

    @Test func capturedTimeRestorationLoadsTheSavedFramesMetadata() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let support = root.appending(path: "Support", directoryHint: .isDirectory)
        let photos = try makePhotos(["A.jpg", "B.jpg"], in: root)
        for (index, name) in ["A.jpg", "B.jpg"].enumerated() {
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: 1_700_000_000 + Double(index))],
                ofItemAtPath: photos.appending(path: name).path
            )
        }
        let captures = try #require(try await scan(photos).last).captures
        let target = try #require(captures.first { $0.filename == "A.jpg" })
        let initial = testWorkspace(supportDirectory: support)
        let snapshot = try await initial.metadata.read(target.sidecar)
        _ = try await initial.metadata.apply(
            XMPPatch(rating: .set(4)), to: target.sidecar, expected: snapshot.version, sourceFiles: [target.primary]
        )
        let original = try open(photos, in: initial)
        await original.scanTask?.value
        original.sort = .captured
        initial.changeFilters()
        await original.dateTask?.value
        initial.select(target.id)
        await initial.flushReviewSessions()?.value
        initial.close(original)

        let reopened = testWorkspace(supportDirectory: support)
        let restored = try open(photos, in: reopened)
        defer { reopened.close(restored) }
        await restored.scanTask?.value
        await restored.dateTask?.value
        await reopened.focusedMetadataTask?.value
        #expect(restored.sort == .captured)
        #expect(restored.focused?.id == target.id)
        #expect(reopened.drafts[target.id]?.value.rating == 4)
    }

    @Test func colorClassSortReadsEveryCaptureAndRestoresReverseAfterRelaunch() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let support = root.appending(path: "Support", directoryHint: .isDirectory)
        let photos = try makePhotos([
            "1-unlabeled.jpg", "10-yellow.jpg", "2-blue.jpg", "2-blue.nef",
            "3-red.jpg", "4-red.jpg", "5-cleared.jpg", "7-unknown.jpg"
        ], in: root)
        let captures = try #require(try await scan(photos).last).captures
        let initial = testWorkspace(supportDirectory: support)
        let values: [String: XMPChange<String>] = [
            "10-yellow.jpg": .set("aMbEr"), "2-blue.nef": .set("Blue"), "3-red.jpg": .set("Red"),
            "4-red.jpg": .set("RED"), "5-cleared.jpg": .clear, "7-unknown.jpg": .set("Studio")
        ]
        for capture in captures {
            guard let value = values[capture.filename] else { continue }
            let snapshot = try await initial.metadata.read(capture.sidecar)
            _ = try await initial.metadata.apply(
                XMPPatch(label: value), to: capture.sidecar, expected: snapshot.version,
                sourceFiles: capture.files.filter { $0.kind.isImage }
            )
            if capture.filename == "5-cleared.jpg" {
                initial.marksStore.setLocalMark(LocalMark(label: .red), for: capture.id)
            }
        }
        let original = try open(photos, in: initial)
        await original.scanTask?.value
        original.sort = .colorClass
        initial.changeFilters()
        await original.allRatingsTask?.value
        let forward = ["3-red.jpg", "4-red.jpg", "10-yellow.jpg", "2-blue.nef", "1-unlabeled.jpg", "5-cleared.jpg", "7-unknown.jpg"]
        #expect(original.visible.map(\.filename) == forward)
        let paired = original.visible.first { $0.isPair }
        let blue = try #require(paired)
        initial.select(blue.id)
        original.reverse = true
        initial.changeFilters()
        #expect(original.visible.map(\.filename) == Array(forward.reversed()))
        #expect(original.focused?.id == blue.id)
        #expect(initial.currentSelection.map(\.id) == [blue.id])
        await initial.flushReviewSessions()?.value
        initial.close(original)

        let reopened = testWorkspace(supportDirectory: support)
        let restored = try open(photos, in: reopened)
        defer { reopened.close(restored) }
        await restored.scanTask?.value
        await restored.allRatingsTask?.value
        #expect(restored.sort == .colorClass)
        #expect(restored.reverse)
        #expect(restored.visible.map(\.filename) == Array(forward.reversed()))
        #expect(restored.focused?.id == blue.id)
        #expect(restored.selection.isEmpty)
    }

    @Test func aVerifiedColorLabelEditReordersWithoutChangingTheSelectedFrame() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let photos = try makePhotos(["A.jpg", "B.jpg"], in: root)
        let workspace = testWorkspace(supportDirectory: root.appending(path: "Support", directoryHint: .isDirectory))
        workspace.preferences.metadataWriteMode = .sidecar
        workspace.refreshHistory()
        await workspace.historyTask?.value
        let tab = try open(photos, in: workspace)
        defer { workspace.close(tab) }
        await tab.scanTask?.value
        let selected = try #require(tab.visible.last)
        workspace.select(selected.id)
        tab.sort = .colorClass
        workspace.changeFilters()
        await tab.allRatingsTask?.value
        await workspace.focusedMetadataTask?.value
        let task = try #require(workspace.setLabel(.red, surfaceMode: .grid))
        await task.value
        #expect(tab.visible.map(\.filename) == ["B.jpg", "A.jpg"])
        #expect(tab.focused?.id == selected.id)
        #expect(workspace.currentSelection.map(\.id) == [selected.id])
        #expect(try await workspace.metadata.read(selected.sidecar).metadata.label == "Red")
    }

    private func makeRoot() throws -> URL {
        let root = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appending(path: "frame-review-session-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    private func makePhotos(_ names: [String], in root: URL, name: String = "Photos") throws -> URL {
        let photos = root.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: false)
        for name in names { try Data([0]).write(to: photos.appending(path: name)) }
        return photos
    }

    private func open(_ photos: URL, in workspace: Workspace) throws -> ReviewTab {
        workspace.addTab(FolderLease(photos))
        return try #require(workspace.activeTab)
    }

    private func scan(_ photos: URL) async throws -> [FolderScan] {
        var batches: [FolderScan] = []
        for try await batch in PhotoLibrary.scan(photos) { batches.append(batch) }
        return batches
    }

    private func eventually(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }

    private final class ScanFeed {
        var continuation: AsyncThrowingStream<FolderScan, any Error>.Continuation?

        func scan(
            _ root: URL, previous: [PhotoCapture]?, observe: (@Sendable (FolderScanMilestone) -> Void)?
        ) -> AsyncThrowingStream<FolderScan, any Error> {
            let (stream, continuation) = AsyncThrowingStream<FolderScan, any Error>.makeStream()
            self.continuation = continuation
            return stream
        }
    }
}
