import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

@MainActor
struct FolderScopeTests {
    @Test func nestedScopeKeepsReviewStateAndPersistsWithoutWritingSidecars() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let direct = try fixture.write("Keep-A.jpg")
        let otherDirect = try fixture.write("Keep-Z.jpg")
        let child = try fixture.write("Nested/Keep-A.jpg")
        let ignored = try fixture.write("Nested/Deeper/Ignore.jpg")
        let files = [direct, otherDirect, child, ignored]
        let originalBytes = try files.map { try Data(contentsOf: $0) }
        let childID = PhotoLibrary.captureID(for: child, caseSensitive: PhotoLibrary.caseSensitiveNames(at: fixture.photos))
        let workspace = fixture.workspace()
        workspace.marksStore.setLocalMark(LocalMark(picked: true, label: .red), for: childID)
        workspace.addTab(FolderLease(fixture.photos))
        let tab = try #require(workspace.activeTab)
        await settle(tab)
        #expect(!tab.includesSubfolders)
        #expect(Set(tab.visible.map(\.primary.url)) == [direct, otherDirect])
        let directID = try #require(tab.captures.first { $0.primary.url == direct }?.id)
        tab.reverse = true
        workspace.changeFilters()
        workspace.setFilenameQuery("keep", in: tab)
        workspace.select(directID)

        workspace.setFolderIncludesSubfolders(true, at: fixture.photos)
        await settle(tab)
        #expect(tab.includesSubfolders)
        #expect(tab.scanDirectoryRevision == nil)
        #expect(tab.scanRootIdentity != nil)
        #expect(tab.reverse)
        #expect(tab.filenameQuery == "keep")
        #expect(Set(tab.visible.map(\.primary.url)) == [direct, otherDirect, child])
        #expect(tab.captures.count == 4)
        #expect(tab.focus == directID)
        #expect(tab.selection == [directID])
        #expect(workspace.marksStore.localSnapshot[childID]?.label == .red)
        #expect(!FileManager.default.fileExists(atPath: child.deletingPathExtension().appendingPathExtension("xmp").path))
        if let flush = workspace.flushPendingSaves() { #expect(await flush.value) }
        workspace.close(tab)

        let restored = fixture.workspace()
        #expect(restored.folderIncludesSubfolders(at: fixture.photos))
        #expect(!restored.folderIncludesSubfolders(at: fixture.root))
        restored.addTab(FolderLease(fixture.photos))
        let reopened = try #require(restored.activeTab)
        await settle(reopened)
        #expect(reopened.includesSubfolders)
        #expect(reopened.focus == directID)
        #expect(reopened.filenameQuery == "keep")
        let formerIndex = try #require(reopened.position[childID])
        restored.select(childID)

        restored.setFolderIncludesSubfolders(false, at: fixture.photos)
        await settle(reopened)
        #expect(!reopened.includesSubfolders)
        #expect(reopened.scanDirectoryRevision != nil)
        #expect(reopened.reverse)
        #expect(reopened.filenameQuery == "keep")
        #expect(Set(reopened.visible.map(\.primary.url)) == [direct, otherDirect])
        #expect(reopened.focus == reopened.visible[min(formerIndex, reopened.visible.count - 1)].id)
        #expect(!reopened.selection.contains(childID))
        if let flush = restored.flushPendingSaves() { #expect(await flush.value) }
        restored.close(reopened)
        #expect(!fixture.workspace().folderIncludesSubfolders(at: fixture.photos))
        #expect(try files.map { try Data(contentsOf: $0) } == originalBytes)
        #expect(!FileManager.default.fileExists(atPath: child.deletingPathExtension().appendingPathExtension("xmp").path))
    }

    @Test func aSupersededFlatScanCannotPublishOverTheRequestedNestedScope() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let direct = try fixture.write("A.jpg")
        let child = try fixture.write("Nested/B.jpg")
        var flatResult: FolderScan?
        for try await result in PhotoLibrary.scan(fixture.photos) where result.isComplete {
            flatResult = result
        }
        let stale = try #require(flatResult)
        let (stream, continuation) = AsyncThrowingStream<FolderScan, any Error>.makeStream()
        defer { continuation.finish() }
        var flatStarted = false
        let workspace = testWorkspace(supportDirectory: fixture.support, folderScanner: { _, _, _ in
            flatStarted = true
            return stream
        })
        workspace.addTab(FolderLease(fixture.photos))
        let tab = try #require(workspace.activeTab)
        defer { workspace.close(tab) }
        let deadline = ContinuousClock.now + .seconds(5)
        while !flatStarted, ContinuousClock.now < deadline { await Task.yield() }
        try #require(flatStarted)

        workspace.setFolderIncludesSubfolders(true, at: fixture.photos)
        continuation.yield(stale)
        continuation.finish()
        await settle(tab)

        #expect(tab.includesSubfolders)
        #expect(!tab.isLoading)
        #expect(tab.scanError == nil)
        #expect(Set(tab.visible.map(\.primary.url)) == [direct, child])
    }

    @Test func watchesForDescendantArrivalsWhileNestedScopeIsEnabled() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        _ = try fixture.write("Root.jpg")
        _ = try fixture.write("Nested/Existing.jpg")
        let workspace = fixture.workspace()
        workspace.setFolderIncludesSubfolders(true, at: fixture.photos)
        workspace.addTab(FolderLease(fixture.photos))
        let tab = try #require(workspace.activeTab)
        defer { workspace.close(tab) }
        await settle(tab)
        try #require(tab.watcher != nil)
        let arrival = try fixture.write("Nested/Arrival.jpg")
        let deadline = ContinuousClock.now + .seconds(6)
        while !tab.captures.contains(where: { $0.primary.url == arrival }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(tab.visible.contains { $0.primary.url == arrival })
    }

    private func settle(_ tab: ReviewTab) async {
        while let scan = tab.scanTask { await scan.value }
        await tab.allRatingsTask?.value
        await tab.dateTask?.value
    }

    private struct Fixture {
        let root: URL
        let photos: URL
        var support: URL { root.appending(path: "Support", directoryHint: .isDirectory) }

        init() throws {
            root = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
                .appending(path: "frame-review-folder-scope-\(UUID())", directoryHint: .isDirectory)
            photos = root.appending(path: "Photos", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }

        func write(_ relativePath: String) throws -> URL {
            let url = photos.appending(path: relativePath, directoryHint: .notDirectory)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(relativePath.utf8).write(to: url)
            return url
        }

        @MainActor func workspace() -> Workspace { testWorkspace(supportDirectory: support) }
    }
}
